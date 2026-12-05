import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_promotion.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(8192, (index) => (index * 17) % 251);
final _digest = sha1.convert(_audio).toString();

MusicTrack _track({bool sizeOnly = false}) => MusicTrack(
  id: '115:promotion',
  sourceId: 'promotion',
  title: 'Prepared local recovery',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: sizeOnly ? '' : _digest,
  modifiedAt: 123,
  sourceType: MusicSourceType.cloud115,
);

PlaybackSource _source(MusicTrack track) => PlaybackSource(
  trackId: track.id,
  uri: Uri.https('promotion.invalid', '/audio'),
  headers: {'User-Agent': 'transient-test-agent'},
);

Map<String, Object?> _promotion() => {
  'version': 1,
  'attempt': 'a' * 32,
  'size': _audio.length,
  'sha1': _digest,
};

Future<void> _copySnapshot(Directory source, Directory target) async {
  await target.create(recursive: true);
  await for (final entity in source.list(followLinks: false)) {
    // A copied lock is not an ownership transfer. The new manager takes its own.
    if (entity is File && p.basename(entity.path) != '.lock') {
      await entity.copy(p.join(target.path, p.basename(entity.path)));
    }
  }
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Recovery did not reach its gate');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// Observes actual disk commits made by the real manager. A copied disk image
/// models a restart boundary; it is not an Android/process-kill integration test.
final class _DiskOverrides extends IOOverrides {
  Future<void> Function(String)? beforeManifestWrite;
  Future<void> Function()? beforePartRename;
  Future<void> Function()? afterPartRename;
  Future<void> Function()? beforeBodyOpen;
  Future<void> Function()? beforeBodyRead;
  void Function()? afterBodyClose;
  String? observedBody;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (p.basename(path) != 'manifest.json.tmp' &&
        !path.endsWith('.part') &&
        path != observedBody) {
      return file;
    }
    return _ObservedFile(file, this);
  }
}

final class _ObservedFile implements File {
  _ObservedFile(this.file, this.observer);
  final File file;
  final _DiskOverrides observer;

  @override
  String get path => file.path;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    if (path == observer.observedBody) await observer.beforeBodyOpen?.call();
    final reader = await file.open(mode: mode);
    if (path == observer.observedBody && observer.beforeBodyRead != null) {
      return _ObservedReader(reader, observer);
    }
    return reader;
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);

  @override
  Future<int> length() => file.length();

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    if (p.basename(path) == 'manifest.json.tmp') {
      await observer.beforeManifestWrite?.call(contents);
    }
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String newPath) async {
    if (path.endsWith('.part')) await observer.beforePartRename?.call();
    final renamed = await file.rename(newPath);
    if (path.endsWith('.part')) await observer.afterPartRename?.call();
    return renamed;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ObservedReader implements RandomAccessFile {
  _ObservedReader(this.reader, this.observer);
  final RandomAccessFile reader;
  final _DiskOverrides observer;

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    await observer.beforeBodyRead?.call();
    return reader.readInto(buffer, start, end);
  }

  @override
  Future<void> close() async {
    await reader.close();
    observer.afterBodyClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory sandbox;
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  var account = 'account-a';
  var epoch = 0;
  var sequence = 0;

  Directory nextDirectory(String label) =>
      Directory(p.join(sandbox.path, '$label-${sequence++}'));

  OfflineDownloadManager manager({
    Directory? at,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
    Future<void> Function(List<MusicTrack>)? sync,
    int? quota,
  }) {
    final value = OfflineDownloadManager(
      directory: at ?? directory,
      accountId: () => account.isEmpty ? null : account,
      sessionEpoch: () => epoch,
      resolveSource: resolve ?? (track, _) async => _source(track),
      clientFactory: () =>
          MockClient((_) async => http.Response.bytes(_audio, 200)),
      onCompletedTracksChanged: sync,
      storageQuotaBytes: quota,
    );
    managers.add(value);
    return value;
  }

  Future<({String id, File finalFile, File part, Map<String, Object?> row})>
  seed({
    String status = 'verifying',
    bool part = false,
    bool sizeOnly = false,
    List<int>? bytes,
  }) async {
    await directory.create(recursive: true);
    final track = _track(sizeOnly: sizeOnly);
    final id = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'account-a',
              track.id,
              track.sha1,
              track.fileSize,
              track.modifiedAt,
            ]),
          ),
        )
        .toString();
    final row = <String, Object?>{
      'id': id,
      'account': 'account-a',
      'status': status,
      'received': 0,
      'total': track.fileSize,
      'sha1': '',
      'promotion': _promotion(),
      'track': {
        'id': track.id,
        'sourceId': track.sourceId,
        'title': track.title,
        'extension': track.extension,
        'fileSize': track.fileSize,
        'sha1': track.sha1,
        'modifiedAt': track.modifiedAt,
      },
    };
    await File(p.join(directory.path, 'manifest.json')).writeAsString(
      jsonEncode({
        'version': 1,
        'entries': [row],
      }),
      flush: true,
    );
    final finalFile = File(p.join(directory.path, '$id.flac'));
    final partial = File('${finalFile.path}.part');
    await (part ? partial : finalFile).writeAsBytes(
      bytes ?? _audio,
      flush: true,
    );
    return (id: id, finalFile: finalFile, part: partial, row: row);
  }

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('tuneberth-promotion-');
    sequence = 0;
    directory = nextDirectory('active');
    managers = [];
    account = 'account-a';
    epoch = 0;
  });

  tearDown(() async {
    for (final value in managers.reversed) {
      await value.close();
    }
    await sandbox.delete(recursive: true);
  });

  test('promotion codec is optional, strict, scoped and path-free', () {
    expect(
      OfflinePromotion.decode(null, expectedSize: 0, expectedSha1: ''),
      isNull,
    );
    final value = OfflinePromotion.decode(
      _promotion(),
      expectedSize: _audio.length,
      expectedSha1: _digest.toUpperCase(),
    )!;
    expect(value.encode(), _promotion());
    final entry = OfflineDownload(
      id: 'test',
      accountId: 'account-a',
      track: _track(),
      status: OfflineDownloadStatus.failed,
      filePath: '/unused',
      promotion: value,
    );
    expect(
      entry.copyWith(status: OfflineDownloadStatus.paused).promotion,
      same(value),
    );
    expect(entry.copyWith(clearPromotion: true).promotion, isNull);
    for (final raw in [
      'bad',
      {..._promotion(), 'version': 2},
      {..._promotion(), 'attempt': 'a' * 31},
      {..._promotion(), 'size': 0},
      {..._promotion(), 'size': OfflinePromotion.maximumBytes + 1},
      {..._promotion(), 'sha1': 'f' * 39},
      {..._promotion(), 'path': '/untrusted'},
    ]) {
      expect(
        () => OfflinePromotion.decode(raw, expectedSize: 0, expectedSha1: ''),
        throwsFormatException,
      );
    }
    expect(
      () => OfflinePromotion.decode(
        _promotion(),
        expectedSize: 1,
        expectedSha1: '',
      ),
      throwsFormatException,
    );
    expect(
      () => OfflinePromotion.decode(
        _promotion(),
        expectedSize: 0,
        expectedSha1: 'f' * 40,
      ),
      throwsFormatException,
    );
  });

  for (final sizeOnly in [false, true]) {
    for (final stage in [
      'before-rename',
      'after-rename',
      'before-complete-manifest',
    ]) {
      test(
        'disk snapshot at $stage recovers explicitly with zero HTTP (sizeOnly=$sizeOnly)',
        () async {
          final snapshot = nextDirectory('snapshot');
          final observer = _DiskOverrides();
          var captured = false;
          Future<void> capture() async {
            if (captured) return;
            captured = true;
            await _copySnapshot(directory, snapshot);
          }

          if (stage == 'before-rename') observer.beforePartRename = capture;
          if (stage == 'after-rename') observer.afterPartRename = capture;
          if (stage == 'before-complete-manifest') {
            observer.beforeManifestWrite = (payload) async {
              final rows = (jsonDecode(payload) as Map)['entries'] as List;
              if (rows.any((row) => (row as Map)['status'] == 'completed')) {
                await capture();
              }
            };
          }
          await IOOverrides.runWithIOOverrides(() async {
            final original = manager();
            await original.enqueue(_track(sizeOnly: sizeOnly));
            await original.waitForIdle();
            expect(original.entries.single.isComplete, isTrue);
            expect(original.entries.single.promotion, isNull);
          }, observer);
          expect(captured, isTrue);
          final saved = jsonDecode(
            await File(p.join(snapshot.path, 'manifest.json')).readAsString(),
          ) as Map;
          final savedEntry = (saved['entries'] as List).single as Map;
          expect(savedEntry['promotion'], isNotNull);
          expect(savedEntry['sha1'], '');
          expect(saved.toString(), isNot(contains('promotion.invalid')));
          expect(saved.toString(), isNot(contains('transient-test-agent')));
          var resolutions = 0;
          List<MusicTrack> catalog = [];
          final restored = manager(
            at: snapshot,
            quota: _audio.length,
            resolve: (_, _) async {
              resolutions++;
              throw StateError('No network allowed during local recovery');
            },
            sync: (tracks) async => catalog = tracks,
          );
          await restored.initialize();
          final interrupted = restored.entries.single;
          expect(interrupted.status, OfflineDownloadStatus.failed);
          expect(interrupted.promotion?.sha1, _digest);
          expect(interrupted.receivedBytes, _audio.length);
          expect(restored.completedTracks, isEmpty);
          expect(catalog, isEmpty);
          expect(resolutions, 0);
          await restored.retry(interrupted.id);
          await restored.waitForIdle();
          expect(resolutions, 0);
          expect(restored.entries.single.isComplete, isTrue);
          expect(restored.entries.single.promotion, isNull);
          expect(restored.entries.single.contentSha1, _digest);
          expect(await File(interrupted.filePath).readAsBytes(), _audio);
          expect(await File('${interrupted.filePath}.part').exists(), isFalse);
          expect(restored.storageCommittedBytes, _audio.length);
          expect(catalog.single.id, 'offline:${interrupted.id}');
        },
      );
    }

    test('failed prepared write forbids rename (sizeOnly=$sizeOnly)', () async {
      final observer = _DiskOverrides();
      var rejected = false;
      var renames = 0;
      observer.beforePartRename = () async => renames++;
      observer.beforeManifestWrite = (payload) async {
        final rows = (jsonDecode(payload) as Map)['entries'] as List;
        if (!rejected && rows.any((row) => (row as Map)['promotion'] != null)) {
          rejected = true;
          throw const FileSystemException('prepared write refused');
        }
      };
      await IOOverrides.runWithIOOverrides(() async {
        final downloader = manager();
        await downloader.enqueue(_track(sizeOnly: sizeOnly));
        await downloader.waitForIdle();
        expect(rejected, isTrue);
        expect(renames, 0);
        expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
        expect(downloader.entries.single.promotion, isNull);
        expect(
          await File(downloader.entries.single.filePath).exists(),
          isFalse,
        );
        expect(downloader.completedTracks, isEmpty);
      }, observer);
    });
  }

  test('the whole snapshot is decoded before partial cleanup or catalog publication', () async {
    final fixture = await seed(part: true);
    final secondTrack = Map<String, Object?>.from(fixture.row['track'] as Map)
      ..['id'] = '115:other';
    final secondId = sha256
        .convert(
          utf8.encode(
            jsonEncode(['account-a', '115:other', _digest, _audio.length, 123]),
          ),
        )
        .toString();
    final invalid = Map<String, Object?>.from(fixture.row)
      ..['id'] = secondId
      ..['track'] = secondTrack
      ..['promotion'] = {..._promotion(), 'size': 1};
    final manifest = File(p.join(directory.path, 'manifest.json'));
    final original = jsonEncode({
      'version': 1,
      'entries': [fixture.row, invalid],
    });
    await manifest.writeAsString(original);
    var catalogCalls = 0;
    final downloader = manager(sync: (_) async => catalogCalls++);
    await expectLater(downloader.initialize(), throwsStateError);
    expect(await manifest.readAsString(), original);
    expect(await fixture.part.readAsBytes(), _audio);
    expect(catalogCalls, 0);
  });

  test('completed entries cannot retain a prepared transaction', () async {
    final fixture = await seed(status: 'completed');
    fixture.row['sha1'] = _digest;
    await File(p.join(directory.path, 'manifest.json')).writeAsString(
      jsonEncode({
        'version': 1,
        'entries': [fixture.row],
      }),
    );
    await expectLater(manager().initialize(), throwsStateError);
  });

  for (final partial in [false, true]) {
    test(
      'same-sized corrupt ${partial ? 'part' : 'final'} cannot use the journal as proof',
      () async {
        final fixture = await seed(
          part: partial,
          bytes: List.filled(_audio.length, 91),
        );
        var resolutions = 0;
        final downloader = manager(
          resolve: (_, _) async {
            resolutions++;
            throw StateError('No automatic request');
          },
        );
        await downloader.initialize();
        expect(downloader.entries.single.promotion, isNull);
        expect(downloader.entries.single.receivedBytes, 0);
        expect(downloader.completedTracks, isEmpty);
        expect(resolutions, 0);
        if (partial) expect(await fixture.part.exists(), isFalse);
      },
    );
  }

  for (final status in ['paused', 'cancelled']) {
    test(
      '$status survives restart and only its explicit command finishes locally',
      () async {
        final fixture = await seed(status: status, part: true, sizeOnly: true);
        var resolutions = 0;
        final downloader = manager(
          resolve: (_, _) async {
            resolutions++;
            throw StateError('Local recovery must not resolve a URL');
          },
        );
        await downloader.initialize();
        expect(downloader.entries.single.status.name, status);
        expect(downloader.completedTracks, isEmpty);
        if (status == 'paused') {
          await downloader.retry(fixture.id);
          expect(downloader.entries.single.isPaused, isTrue);
          await downloader.resume(fixture.id);
        } else {
          await downloader.resume(fixture.id);
          expect(
            downloader.entries.single.status,
            OfflineDownloadStatus.cancelled,
          );
          await downloader.retry(fixture.id);
        }
        expect(downloader.entries.single.isComplete, isTrue);
        expect(resolutions, 0);
      },
    );
  }

  for (final nextAccount in ['', 'account-b']) {
    test(
      'uncommitted prepared recovery requires its account ($nextAccount)',
      () async {
        final fixture = await seed();
        final downloader = manager();
        await downloader.initialize();
        account = nextAccount;
        epoch++;
        await expectLater(downloader.retry(fixture.id), throwsStateError);
        expect(downloader.completedTracks, isEmpty);
        expect(downloader.entries.single.promotion, isNotNull);
        expect(await fixture.finalFile.readAsBytes(), _audio);
      },
    );
  }

  for (final batch in [false, true]) {
    for (final partial in [false, true]) {
      test(
        '${batch ? 'batch' : 'single'} enqueue reuses prepared ${partial ? 'part' : 'final'} with exact quota and zero HTTP',
        () async {
          await seed(part: partial, sizeOnly: true);
          var resolutions = 0;
          final downloader = manager(
            quota: _audio.length,
            resolve: (_, _) async {
              resolutions++;
              throw StateError('Prepared admissions must finish locally');
            },
          );
          await downloader.initialize();
          if (batch) {
            final result = await downloader
                .enqueueBatch([_track(sizeOnly: true), _track(sizeOnly: true)])
                .timeout(const Duration(seconds: 2));
            expect(result.accepted, 1);
            expect(result.skipped, 1);
            expect(result.failed, 0);
          } else {
            await downloader.enqueue(_track(sizeOnly: true));
          }
          await downloader.waitForIdle();
          expect(resolutions, 0);
          expect(downloader.entries.single.isComplete, isTrue);
          expect(downloader.entries.single.promotion, isNull);
          expect(downloader.storageCommittedBytes, _audio.length);
          expect(
            await File(downloader.entries.single.filePath).readAsBytes(),
            _audio,
          );
        },
      );
    }
  }

  for (final command in ['pause', 'cancel', 'remove', 'logout']) {
    test(
      '$command revokes a prepared recovery while its hash is waiting',
      () async {
        final fixture = await seed();
        final observer = _DiskOverrides()
          ..observedBody = fixture.finalFile.path;
        final entered = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        await IOOverrides.runWithIOOverrides(() async {
          final downloader = manager();
          await downloader.initialize();
          var armed = true;
          observer.beforeBodyOpen = () async {
            if (!armed) return;
            armed = false;
            entered.complete();
            await release.future;
          };
          final retrying = downloader.retry(fixture.id);
          await entered.future;
          Future<void>? changing;
          if (command == 'pause') changing = downloader.pause(fixture.id);
          if (command == 'cancel') changing = downloader.cancel(fixture.id);
          if (command == 'remove') changing = downloader.remove(fixture.id);
          if (command == 'logout') {
            account = '';
            epoch++;
            downloader.cancelForSessionChange();
          }
          release.complete();
          await retrying;
          await changing;
          await downloader.waitForIdle();
          expect(downloader.completedTracks, isEmpty);
          if (command == 'remove') {
            expect(downloader.entries, isEmpty);
          } else {
            expect(
              downloader.entries.single.status,
              command == 'pause'
                  ? OfflineDownloadStatus.paused
                  : OfflineDownloadStatus.cancelled,
            );
          }
        }, observer);
      },
    );
  }

  for (final command in ['cancel', 'logout']) {
    test(
      '$command while recovered catalog is saving cannot publish completion',
      () async {
        final fixture = await seed();
        final entered = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        final downloader = manager(
          sync: (tracks) async {
            if (tracks.isEmpty || entered.isCompleted) return;
            entered.complete();
            await release.future;
          },
        );
        await downloader.initialize();
        final retrying = downloader.retry(fixture.id);
        await entered.future;
        if (command == 'logout') {
          account = '';
          epoch++;
          downloader.cancelForSessionChange();
        } else {
          await downloader.cancel(fixture.id);
        }
        release.complete();
        await retrying;
        expect(downloader.completedTracks, isEmpty);
        expect(
          downloader.entries.single.status,
          OfflineDownloadStatus.cancelled,
        );
      },
    );
  }

  test(
    'remove waits for the real prepared body reader to close before deleting',
    () async {
      final fixture = await seed();
      final observer = _DiskOverrides()..observedBody = fixture.finalFile.path;
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await IOOverrides.runWithIOOverrides(() async {
        List<MusicTrack> catalog = [];
        final downloader = manager(sync: (tracks) async => catalog = tracks);
        await downloader.initialize();
        var readerClosed = false;
        observer.afterBodyClose = () => readerClosed = true;
        observer.beforeBodyRead = () async {
          if (entered.isCompleted) return;
          entered.complete();
          await release.future;
        };
        final retrying = downloader.retry(fixture.id);
        await entered
            .future; // The underlying RandomAccessFile is already open.
        var removed = false;
        final removing = downloader
            .remove(fixture.id)
            .then((_) => removed = true);
        await _until(
          () =>
              downloader.entries.single.status ==
              OfflineDownloadStatus.cancelled,
        );
        expect(readerClosed, isFalse);
        expect(removed, isFalse);
        expect(await fixture.finalFile.exists(), isTrue);
        release.complete();
        await Future.wait([retrying, removing]);
        expect(readerClosed, isTrue);
        expect(removed, isTrue);
        expect(downloader.entries, isEmpty);
        expect(catalog, isEmpty);
        expect(await fixture.finalFile.exists(), isFalse);
        expect(await fixture.part.exists(), isFalse);
        expect(downloader.storageCommittedBytes, 0);
      }, observer);
    },
  );

  test('remove waits for a real promotion rename future before deleting and returning', () async {
    final fixture = await seed(part: true, sizeOnly: true);
    final observer = _DiskOverrides();
    final entered = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    await IOOverrides.runWithIOOverrides(() async {
      List<MusicTrack> catalog = [];
      final downloader = manager(sync: (tracks) async => catalog = tracks);
      await downloader.initialize();
      observer.afterPartRename = () async {
        if (entered.isCompleted) return;
        entered.complete();
        await release.future;
      };
      final retrying = downloader.retry(fixture.id);
      await entered
          .future; // Native rename finished; its awaited Future has not.
      expect(await fixture.finalFile.exists(), isTrue);
      expect(await fixture.part.exists(), isFalse);
      var removed = false;
      final removing = downloader
          .remove(fixture.id)
          .then((_) => removed = true);
      await _until(
        () =>
            downloader.entries.single.status == OfflineDownloadStatus.cancelled,
      );
      expect(removed, isFalse);
      expect(await fixture.finalFile.exists(), isTrue);
      release.complete();
      await Future.wait([retrying, removing]);
      expect(removed, isTrue);
      expect(downloader.entries, isEmpty);
      expect(catalog, isEmpty);
      expect(await fixture.finalFile.exists(), isFalse);
      expect(await fixture.part.exists(), isFalse);
      expect(downloader.storageCommittedBytes, 0);
    }, observer);
  });

  test(
    'a verified prepared part replaces an unusable final without redownloading',
    () async {
      final fixture = await seed(part: true);
      await fixture.finalFile.writeAsBytes(List.filled(_audio.length, 94));
      var resolutions = 0;
      final downloader = manager(
        resolve: (_, _) async {
          resolutions++;
          throw StateError('A valid prepared part already owns all bytes');
        },
      );
      await downloader.initialize();
      expect(downloader.storageCommittedBytes, 2 * _audio.length);
      await downloader.retry(fixture.id);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await fixture.finalFile.readAsBytes(), _audio);
      expect(await fixture.part.exists(), isFalse);
      expect(downloader.storageCommittedBytes, _audio.length);
      expect(resolutions, 0);
    },
  );

  test('single and batch admission reserve prepared metadata before accepting a large manifest', () async {
    final original = manager();
    await original.enqueue(_track());
    await original.waitForIdle();
    final payload = jsonDecode(
      await File(p.join(directory.path, 'manifest.json')).readAsString(),
    ) as Map;
    final row =
        Map<String, Object?>.from((payload['entries'] as List).single as Map)
          ..['status'] = 'downloading'
          ..['received'] = 1 << 44
          ..['total'] = 1 << 44
          ..['sha1'] = 'f' * 40;
    (row['track'] as Map)['title'] = '';
    final withoutPrepared = utf8
        .encode(
          jsonEncode({
            'version': 1,
            'entries': [row],
          }),
        )
        .length;
    final huge = _track().copyWith(
      title: 'x' * (16 * 1024 * 1024 - withoutPrepared - 1),
    );
    var resolutions = 0;
    final single = manager(
      at: nextDirectory('single'),
      resolve: (_, _) async {
        resolutions++;
        throw StateError('An over-capacity manifest must not reach transport');
      },
    );
    await expectLater(single.enqueue(huge), throwsStateError);
    expect(single.entries, isEmpty);
    final batch = manager(
      at: nextDirectory('batch'),
      resolve: (_, _) async {
        resolutions++;
        throw StateError('An over-capacity manifest must not reach transport');
      },
    );
    final result = await batch.enqueueBatch([huge]);
    expect(result.accepted, 0);
    expect(result.failed, 1);
    expect(batch.entries, isEmpty);
    expect(resolutions, 0);
  });
}
