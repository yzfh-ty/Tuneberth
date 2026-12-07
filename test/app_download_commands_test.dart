import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Exercise the real optimistic cache and durable readback contract.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_download_commands.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _track = MusicTrack(
  id: '115:download-command',
  sourceId: 'download-command',
  sourceType: MusicSourceType.cloud115,
  title: 'Download command',
  extension: 'flac',
);
const _entry = OfflineDownload(
  id: 'download-id',
  accountId: 'account-id',
  track: _track,
  status: OfflineDownloadStatus.downloading,
  filePath: '/fixture/download.flac',
  intentRevision: 7,
  queueOrdinal: 11,
);
final _source = PlaybackSource(
  trackId: _track.id,
  uri: Uri.file('/fixture/download.flac'),
);
const _batchResult = OfflineEnqueueBatchResult(
  accepted: 2,
  skipped: 3,
  failed: 4,
);

final class _Downloads extends ChangeNotifier implements OfflineDownloads {
  final calls = <String>[];
  Completer<void>? gate;
  void Function(String name)? onInvoke;
  Object? synchronousFailure;
  List<MusicTrack>? batch;

  @override
  OfflineConnectionState connectionState = OfflineConnectionState.ready;
  @override
  String? errorMessage;
  @override
  List<OfflineDownload> entries = [_entry];
  @override
  int? storageQuotaBytes = 8192;
  @override
  int storageCommittedBytes = 1024;
  @override
  OfflineDownload? entryFor(MusicTrack track) =>
      entries.where((entry) => entry.track.id == track.id).firstOrNull;

  void publish() => notifyListeners();

  Future<void> _command(String name) {
    calls.add(name);
    onInvoke?.call(name);
    notifyListeners();
    final failure = synchronousFailure;
    if (failure != null) throw failure;
    return gate?.future ?? Future.value();
  }

  @override
  Future<void> enqueue(MusicTrack track) => _command('enqueue');
  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(Iterable<MusicTrack> tracks) {
    batch = tracks.toList();
    return _command('enqueueBatch').then((_) => _batchResult);
  }

  @override
  Future<void> pause(String id) => _command('pause');
  @override
  Future<void> resume(String id) => _command('resume');
  @override
  Future<void> cancel(String id) => _command('cancel');
  @override
  Future<void> retry(String id) => _command('retry');
  @override
  Future<void> remove(String id) => _command('remove');
  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) =>
      _command('resolveLocalSource').then((_) => _source);
  @override
  Future<void> setStorageQuotaBytes(int? value) =>
      _command('setStorageQuotaBytes');
}

final _actions = <String, Future<dynamic> Function(AppDownloadCommands)>{
  'enqueue': (commands) => commands.enqueue(_track),
  'enqueueBatch': (commands) => commands.enqueueBatch([_track, _track]),
  'pause': (commands) => commands.pause(_entry.id),
  'resume': (commands) => commands.resume(_entry.id),
  'cancel': (commands) => commands.cancel(_entry.id),
  'retry': (commands) => commands.retry(_entry.id),
  'remove': (commands) => commands.remove(_entry.id),
  'resolveLocalSource': (commands) => commands.resolveLocalSource(_track),
  'setStorageQuotaBytes': (commands) => commands.setStorageQuotaBytes(16384),
};

Completer<void> _gate() {
  final result = Completer<void>();
  addTearDown(() {
    if (!result.isCompleted) result.complete();
  });
  return result;
}

Iterable<MusicTrack> _reentrantBatch(VoidCallback enter) sync* {
  enter();
  yield _track;
  yield _track;
}

final class _QuotaStore extends InMemorySharedPreferencesStore {
  _QuotaStore() : super.empty();

  final writeEntered = Completer<void>();
  final readEntered = Completer<void>();
  late Completer<void> writeRelease;
  late Completer<void> readRelease;
  var writes = 0;
  var rejectWrite = false;
  var _readArmed = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes++;
    writeEntered.complete();
    await writeRelease.future;
    if (rejectWrite) return false;
    final result = await super.setValue(valueType, key, value);
    _readArmed = true;
    return result;
  }

  @override
  Future<Map<String, Object>> getAll() async {
    if (_readArmed) {
      _readArmed = false;
      readEntered.complete();
      await readRelease.future;
    }
    return super.getAll();
  }

  Future<Map<String, Object>> readDurable() => super.getAll();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final action in _actions.entries) {
    test('${action.key} rejects after pure synchronous retirement', () async {
      final raw = _Downloads();
      addTearDown(raw.dispose);
      final commands = AppDownloadCommands(downloads: raw);
      var notifications = 0;
      commands.addListener(() => notifications++);
      commands.beginRetirement();
      commands.beginRetirement();
      expect(raw.calls, isEmpty);
      expect(notifications, 0);
      await expectLater(action.value(commands), throwsStateError);
      await commands.drainAccepted();
      expect(raw.calls, isEmpty);
      expect(raw.entries.single.intent, OfflineDownloadIntent.running);
      expect(raw.entries.single.intentRevision, 7);
      expect(raw.entries.single.queueOrdinal, 11);
    });

    test(
      '${action.key} registers before synchronous listener retirement',
      () async {
        final raw = _Downloads()..gate = _gate();
        addTearDown(raw.dispose);
        final commands = AppDownloadCommands(downloads: raw);
        Future<void>? draining;
        var drained = false;
        commands.addListener(() {
          commands.beginRetirement();
          draining = commands.drainAccepted();
          unawaited(draining!.then((_) => drained = true));
        });
        final accepted = action.value(commands);
        expect(raw.calls, [action.key]);
        expect(draining, isNotNull);
        expect(identical(commands.drainAccepted(), draining), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(drained, isFalse);
        raw.gate!.complete();
        final result = await accepted;
        await draining;
        expect(drained, isTrue);
        expect(raw.calls, [action.key]);
        if (action.key == 'enqueueBatch') expect(result, same(_batchResult));
        if (action.key == 'resolveLocalSource') expect(result, same(_source));
      },
    );

    for (final synchronous in [true, false]) {
      test(
        '${action.key} forwards ${synchronous ? 'sync' : 'async'} failure once without replay',
        () async {
          final failure = StateError('uncertain ${action.key} acknowledgement');
          final raw = _Downloads();
          addTearDown(raw.dispose);
          if (synchronous) {
            raw.synchronousFailure = failure;
          } else {
            raw.gate = _gate();
          }
          final commands = AppDownloadCommands(downloads: raw);
          final accepted = action.value(commands);
          final failed = expectLater(accepted, throwsA(same(failure)));
          final draining = commands.drainAccepted();
          if (!synchronous) raw.gate!.completeError(failure);
          await failed;
          await draining;
          await commands.drainAccepted();
          expect(raw.calls, [action.key]);
        },
      );
    }
  }

  test(
    'batch iterable reentry cannot outrun registration and keeps occurrences',
    () async {
      final raw = _Downloads()..gate = _gate();
      addTearDown(raw.dispose);
      final commands = AppDownloadCommands(downloads: raw);
      Future<void>? draining;
      var drained = false;
      final accepted = commands.enqueueBatch(
        _reentrantBatch(() {
          commands.beginRetirement();
          draining = commands.drainAccepted();
          unawaited(draining!.then((_) => drained = true));
        }),
      );
      expect(raw.batch, [_track, _track]);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      raw.gate!.complete();
      expect(await accepted, same(_batchResult));
      await draining;
      expect(drained, isTrue);
      expect(raw.calls, ['enqueueBatch']);
    },
  );

  test('retired batch never enumerates caller code', () async {
    final raw = _Downloads();
    addTearDown(raw.dispose);
    final commands = AppDownloadCommands(downloads: raw)..beginRetirement();
    var enumerated = false;
    await expectLater(
      commands.enqueueBatch(_reentrantBatch(() => enumerated = true)),
      throwsStateError,
    );
    expect(enumerated, isFalse);
    expect(raw.calls, isEmpty);
  });

  test(
    'drain waits every accepted operation rather than the first completion',
    () async {
      final first = _gate();
      final last = _gate();
      final raw = _Downloads()..gate = first;
      addTearDown(raw.dispose);
      final commands = AppDownloadCommands(downloads: raw);
      final enqueue = commands.enqueue(_track);
      raw.gate = last;
      final resolve = commands.resolveLocalSource(_track);
      var drained = false;
      final draining = commands.drainAccepted();
      unawaited(draining.then((_) => drained = true));
      first.complete();
      await enqueue;
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      last.complete();
      await resolve;
      await draining;
      expect(drained, isTrue);
      expect(raw.calls, ['enqueue', 'resolveLocalSource']);
    },
  );

  test(
    'projection and listeners still forward after retirement without ownership',
    () async {
      final raw = _Downloads();
      addTearDown(raw.dispose);
      final commands = AppDownloadCommands(downloads: raw);
      var notifications = 0;
      void listener() => notifications++;
      commands.addListener(listener);
      final snapshot = commands.entries;
      commands.beginRetirement();
      await commands.drainAccepted();
      raw.connectionState = OfflineConnectionState.unavailable;
      raw.errorMessage = 'retained owner projection';
      raw.storageQuotaBytes = 32768;
      raw.storageCommittedBytes = 2048;
      raw.publish();
      expect(notifications, 1);
      expect(commands.connectionState, OfflineConnectionState.unavailable);
      expect(commands.errorMessage, 'retained owner projection');
      expect(commands.storageQuotaBytes, 32768);
      expect(commands.storageCommittedBytes, 2048);
      expect(commands.entryFor(_track), same(_entry));
      expect(() => snapshot.clear(), throwsUnsupportedError);
      raw.entries.clear();
      expect(snapshot, [_entry]);
      expect(commands.entries, isEmpty);
      commands.removeListener(listener);
      raw.publish();
      expect(notifications, 1);
      expect(raw.calls, isEmpty);
    },
  );

  for (final rejectWrite in [false, true]) {
    test(
      'real manager quota ${rejectWrite ? 'failure settles without replay' : 'drains durable write and preference readback'}',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'tuneberth_download_commands_quota_',
        );
        addTearDown(() => directory.delete(recursive: true));
        SharedPreferences.setMockInitialValues({});
        final store = _QuotaStore()
          ..writeRelease = _gate()
          ..readRelease = _gate()
          ..rejectWrite = rejectWrite;
        SharedPreferencesStorePlatform.instance = store;
        final preferences = await AppPreferences.load();
        final manager = OfflineDownloadManager(
          directory: directory,
          accountId: () => 'account-id',
          sessionEpoch: () => 1,
          resolveSource: (track, _) async => _source,
          storageQuotaBytes: 8192,
          saveStorageQuota: preferences.setOfflineStorageQuotaBytes,
        );
        addTearDown(manager.close);
        await manager.initialize();
        final commands = AppDownloadCommands(downloads: manager);
        final saving = commands.setStorageQuotaBytes(16384);
        final failed = rejectWrite
            ? expectLater(saving, throwsStateError)
            : null;
        await store.writeEntered.future;
        commands.beginRetirement();
        var drained = false;
        final draining = commands.drainAccepted();
        unawaited(draining.then((_) => drained = true));
        await Future<void>.delayed(Duration.zero);
        expect(drained, isFalse);
        expect(manager.storageQuotaBytes, 8192);
        store.writeRelease.complete();
        if (rejectWrite) {
          await failed;
          expect(preferences.offlineStorageQuotaBytes, isNull);
          expect(manager.storageQuotaBytes, 8192);
        } else {
          await store.readEntered.future;
          expect(
            (await store
                .readDurable())['flutter.tuneberth.offline.storage_quota_bytes'],
            16384,
          );
          expect(manager.storageQuotaBytes, 8192);
          expect(drained, isFalse);
          store.readRelease.complete();
          await saving;
          expect(preferences.offlineStorageQuotaBytes, 16384);
          expect(manager.storageQuotaBytes, 16384);
        }
        await draining;
        await commands.drainAccepted();
        expect(drained, isTrue);
        expect(store.writes, 1);
        expect(manager.connectionState, OfflineConnectionState.ready);
      },
    );
  }

  test('real resolve repair drains manifest and SQLite publication after retirement', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_download_commands_resolve_',
    );
    addTearDown(() => directory.delete(recursive: true));
    final database = await MusicDatabase.open(
      customPath: p.join(directory.path, 'library.sqlite'),
    );
    addTearDown(database.close);
    final bytes = List<int>.generate(4096, (index) => index % 251);
    final track = _track.copyWith(
      fileSize: bytes.length,
      sha1: sha1.convert(bytes).toString(),
    );
    final publishEntered = Completer<void>();
    final publishRelease = _gate();
    var holdPublication = false;
    var publications = 0;
    var requests = 0;
    final manager = OfflineDownloadManager(
      directory: Directory(p.join(directory.path, 'downloads')),
      accountId: () => 'account-id',
      sessionEpoch: () => 1,
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.parse('https://download.invalid/audio.flac'),
      ),
      clientFactory: () => MockClient((_) async {
        requests++;
        return http.Response.bytes(bytes, 200);
      }),
      onCompletedTracksChanged: (tracks) async {
        if (holdPublication) {
          publishEntered.complete();
          await publishRelease.future;
        }
        await database.syncTracksForSource(MusicSourceType.offline, tracks);
        publications++;
      },
      requireCatalogSync: true,
    );
    addTearDown(manager.close);
    await manager.enqueue(track);
    await manager.waitForIdle();
    final entry = manager.entries.single;
    expect(entry.isComplete, isTrue);
    final revision = await database.getCatalogRevision();
    final published = publications;
    await File(entry.filePath).writeAsBytes([1, 2, 3], flush: true);
    holdPublication = true;
    final commands = AppDownloadCommands(downloads: manager);
    final resolving = commands.resolveLocalSource(entry.localTrack);
    await publishEntered.future;
    commands.beginRetirement();
    var drained = false;
    final draining = commands.drainAccepted();
    unawaited(draining.then((_) => drained = true));
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    expect(publications, published);
    expect(await database.getCatalogRevision(), revision);
    final manifest = jsonDecode(
      await File(p.join(directory.path, 'downloads', 'manifest.json'))
          .readAsString(),
    ) as Map<String, dynamic>;
    expect((manifest['entries'] as List).single['status'], 'failed');
    publishRelease.complete();
    expect(await resolving, isNull);
    await draining;
    expect(drained, isTrue);
    expect(publications, published + 1);
    expect(await database.getCatalogRevision(), greaterThan(revision));
    expect((await database.getAllTracks()).single.id, entry.localTrack.id);
    expect(manager.entries.single.status, OfflineDownloadStatus.failed);
    expect(manager.entries.single.intentRevision, entry.intentRevision);
    expect(manager.entries.single.queueOrdinal, entry.queueOrdinal);
    expect(manager.connectionState, OfflineConnectionState.ready);
    expect(requests, 1);
    await expectLater(commands.resolveLocalSource(track), throwsStateError);
  });
}
