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
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _quotaExceeded = '离线存储配额不足，请清理文件或提高配额后重试';
const _quotaTooSmall = '离线存储配额不能低于已占用和已预留的空间';
final _audio = List<int>.generate(8, (index) => index + 1);

MusicTrack _track({String id = '1', int? size, List<int>? bytes}) {
  final body = bytes ?? _audio;
  return MusicTrack(
    id: '115:$id',
    sourceId: id,
    sourceType: MusicSourceType.cloud115,
    title: '配额测试 $id',
    extension: 'flac',
    fileSize: size ?? body.length,
    sha1: sha1.convert(body).toString(),
  );
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Download did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

Matcher _stateError(String message) => throwsA(
  isA<StateError>().having((error) => error.message, 'message', message),
);

/// Pause after promotion but before the completed record is published.
final class _PromotionOverrides extends IOOverrides {
  final promoted = Completer<void>();
  final release = Completer<void>();
  bool armed = false;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!path.endsWith('.part.resume.json')) return file;
    return _PromotionMetadataFile(file, () async {
      if (!armed) return;
      armed = false;
      promoted.complete();
      await release.future;
    });
  }
}

final class _PromotionMetadataFile implements File {
  _PromotionMetadataFile(this.file, this.beforeDelete);
  final File file;
  final Future<void> Function() beforeDelete;

  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<int> length() => file.length();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      file.readAsString(encoding: encoding);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await beforeDelete();
    return file.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ScanningDirectory implements Directory {
  _ScanningDirectory(this.directory);
  final Directory directory;
  bool failNextScan = false;

  @override
  String get path => directory.path;
  @override
  Future<Directory> create({bool recursive = false}) =>
      directory.create(recursive: recursive);
  @override
  Future<String> resolveSymbolicLinks() => directory.resolveSymbolicLinks();
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) {
    if (failNextScan) {
      failNextScan = false;
      return Stream.error(const FileSystemException('injected scan failure'));
    }
    return directory.list(recursive: recursive, followLinks: followLinks);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late List<OfflineDownloadManager> managers;

  OfflineDownloadManager manager({
    int? quota,
    Directory? storage,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
    Future<http.StreamedResponse> Function(http.BaseRequest)? handle,
  }) {
    final result = OfflineDownloadManager(
      directory: storage ?? directory,
      accountId: () => 'account-a',
      sessionEpoch: () => 1,
      storageQuotaBytes: quota,
      resolveSource:
          resolve ??
          (track, _) async => PlaybackSource(
            trackId: track.id,
            uri: Uri.https('quota.invalid', '/${track.sourceId}'),
          ),
      clientFactory: () => MockClient.streaming(
        (request, _) async => handle != null
            ? handle(request)
            : http.StreamedResponse(
                Stream.value(_audio),
                200,
                contentLength: _audio.length,
              ),
      ),
    );
    managers.add(result);
    return result;
  }

  Completer<void> gate() {
    final result = Completer<void>();
    addTearDown(() {
      if (!result.isCompleted) result.complete();
    });
    return result;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-quota-');
    managers = [];
  });

  tearDown(() async {
    for (final item in managers.reversed) {
      await item.close();
    }
    await directory.delete(recursive: true);
  });

  test('unlimited is the default and invalid quotas are rejected', () async {
    final downloader = manager();
    await downloader.initialize();
    expect(downloader.storageQuotaBytes, isNull);
    expect(downloader.storageCommittedBytes, 0);
    expect(() => downloader.setStorageQuotaBytes(0), throwsArgumentError);
    expect(() => downloader.setStorageQuotaBytes(-1), throwsArgumentError);
    expect(() => manager(quota: 0), throwsArgumentError);
    await downloader.setStorageQuotaBytes(1);
    await downloader.setStorageQuotaBytes(null);
    expect(downloader.storageQuotaBytes, isNull);
  });

  test('single admissions reserve known sizes before network work', () async {
    final release = gate();
    final downloader = manager(
      quota: _audio.length,
      resolve: (track, _) async {
        await release.future;
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('quota.invalid'),
        );
      },
    );
    await downloader.enqueue(_track());
    expect(downloader.storageCommittedBytes, _audio.length);
    await expectLater(
      downloader.enqueue(_track(id: '2')),
      _stateError(_quotaExceeded),
    );
    expect(downloader.entries, hasLength(1));
    var persisted = false;
    await expectLater(
      downloader.setStorageQuotaBytes(
        _audio.length - 1,
        persist: (_) async => persisted = true,
      ),
      _stateError(_quotaTooSmall),
    );
    expect(persisted, isFalse);
    release.complete();
    await downloader.waitForIdle();
    expect(downloader.entries.single.isComplete, isTrue);
    expect(downloader.storageCommittedBytes, _audio.length);
  });

  test(
    'batch reserves the whole accepted selection without overcommit',
    () async {
      final release = gate();
      final downloader = manager(
        quota: 2 * _audio.length,
        resolve: (track, _) async {
          await release.future;
          return PlaybackSource(
            trackId: track.id,
            uri: Uri.https('quota.invalid'),
          );
        },
      );
      final result = await downloader.enqueueBatch([
        _track(),
        _track(id: '2'),
        _track(id: '3'),
        _track(),
      ]);
      expect(result.accepted, 2);
      expect(result.failed, 1);
      expect(result.skipped, 1);
      expect(downloader.storageCommittedBytes, 2 * _audio.length);
      await expectLater(
        downloader.enqueue(_track(id: '4')),
        _stateError(_quotaExceeded),
      );
      release.complete();
      await downloader.waitForIdle();
      expect(downloader.completedTracks, hasLength(2));
      expect(downloader.storageCommittedBytes, 2 * _audio.length);
    },
  );

  test(
    'completed audio survives restart and management files use no audio quota',
    () async {
      final downloader = manager(quota: _audio.length);
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      await downloader.close();
      final restored = manager(quota: _audio.length);
      await restored.initialize();
      expect(restored.entries.single.isComplete, isTrue);
      expect(restored.storageCommittedBytes, _audio.length);
      await restored.setStorageQuotaBytes(_audio.length);
      await expectLater(
        restored.enqueue(_track(id: '2')),
        _stateError(_quotaExceeded),
      );
      await restored.remove(restored.entries.single.id);
      expect(restored.storageCommittedBytes, 0);
      await restored.enqueue(_track(id: '2'));
      await restored.waitForIdle();
      expect(restored.entries.single.isComplete, isTrue);
    },
  );

  test('strictly owned orphan audio and partials count without deleting user files', () async {
    final downloader = manager();
    await downloader.initialize();
    final owned = File(p.join(directory.path, '${'a' * 64}.flac'));
    final partial = File(p.join(directory.path, '${'b' * 64}.flac.part'));
    final user = File(p.join(directory.path, 'my-song.flac'));
    final metadata = File(
      p.join(directory.path, '${'b' * 64}.flac.part.resume.json'),
    );
    final uppercase = File(p.join(directory.path, '${'C' * 64}.flac'));
    await owned.writeAsBytes([1, 2, 3]);
    await partial.writeAsBytes([4, 5]);
    await user.writeAsBytes(List.filled(100, 6));
    await metadata.writeAsBytes(List.filled(100, 7));
    await uppercase.writeAsBytes(List.filled(100, 8));
    await downloader.setStorageQuotaBytes(5);
    expect(downloader.storageCommittedBytes, 5);
    await expectLater(
      downloader.enqueue(_track()),
      _stateError(_quotaExceeded),
    );
    await expectLater(
      downloader.setStorageQuotaBytes(4),
      _stateError(_quotaTooSmall),
    );
    for (final file in [owned, partial, user, metadata, uppercase]) {
      expect(await file.exists(), isTrue);
    }
  });

  test('a failed preference save keeps the old quota', () async {
    final downloader = manager(quota: 16);
    await downloader.initialize();
    await expectLater(
      downloader.setStorageQuotaBytes(
        8,
        persist: (_) async =>
            throw const FileSystemException('injected preference failure'),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(downloader.storageQuotaBytes, 16);
    await downloader.setStorageQuotaBytes(8);
    expect(downloader.storageQuotaBytes, 8);
  });

  test(
    'quota save holds admissions until durable preference acknowledgement',
    () async {
      final entered = gate();
      final release = gate();
      final downloader = manager();
      await downloader.initialize();
      final saving = downloader.setStorageQuotaBytes(
        4,
        persist: (value) async {
          expect(value, 4);
          entered.complete();
          await release.future;
        },
      );
      await entered.future;
      var admitted = false;
      final admission = expectLater(
        downloader.enqueue(_track()),
        _stateError(_quotaExceeded),
      ).then((_) => admitted = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(admitted, isFalse);
      expect(downloader.storageQuotaBytes, isNull);
      release.complete();
      await saving;
      await admission;
      expect(downloader.entries, isEmpty);
    },
  );

  for (final saveSucceeds in [true, false]) {
    test(
      'unknown-length writer waits for quota persistence ($saveSucceeds)',
      () async {
        final stream = StreamController<List<int>>();
        addTearDown(() async => stream.close());
        final entered = gate();
        final release = gate();
        final downloader = manager(
          handle: (_) async => http.StreamedResponse(stream.stream, 200),
        );
        await downloader.enqueue(_track(size: 0));
        stream.add(_audio.sublist(0, 4));
        await _until(() => downloader.entries.single.receivedBytes == 4);
        final entry = downloader.entries.single;
        final saving = downloader.setStorageQuotaBytes(
          6,
          persist: (_) async {
            entered.complete();
            await release.future;
            if (!saveSucceeds) {
              throw const FileSystemException('injected preference failure');
            }
          },
        );
        final saveResult = saveSucceeds
            ? saving
            : expectLater(saving, throwsA(isA<FileSystemException>()));
        await entered.future;
        stream.add(_audio.sublist(4));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(await File('${entry.filePath}.part').length(), 4);
        expect(downloader.storageQuotaBytes, isNull);
        release.complete();
        await saveResult;
        await stream.close();
        await downloader.waitForIdle();
        if (saveSucceeds) {
          expect(downloader.storageQuotaBytes, 6);
          expect(
            downloader.entries.single.status,
            OfflineDownloadStatus.failed,
          );
          expect(downloader.entries.single.errorMessage, _quotaExceeded);
          expect(downloader.storageCommittedBytes, 4);
          expect(await File('${entry.filePath}.part').length(), 4);
        } else {
          expect(downloader.storageQuotaBytes, isNull);
          expect(downloader.entries.single.isComplete, isTrue);
          expect(downloader.storageCommittedBytes, _audio.length);
        }
      },
    );
  }

  test(
    'unknown-size response reserves declared bytes before writing',
    () async {
      final downloader = manager(quota: _audio.length - 1);
      await downloader.enqueue(_track(size: 0));
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      expect(entry.status, OfflineDownloadStatus.failed);
      expect(entry.errorMessage, _quotaExceeded);
      expect(entry.receivedBytes, 0);
      expect(downloader.storageCommittedBytes, 0);
      expect(await File('${entry.filePath}.part').exists(), isFalse);
    },
  );

  test(
    'a retry keeps the total learned from an earlier response reserved',
    () async {
      final release = gate();
      var requests = 0;
      var resolves = 0;
      final downloader = manager(
        quota: _audio.length,
        resolve: (track, _) async {
          if (++resolves > 1) await release.future;
          return PlaybackSource(
            trackId: track.id,
            uri: Uri.https('quota.invalid'),
          );
        },
        handle: (_) async {
          if (++requests == 1) {
            return http.StreamedResponse(
              (() async* {
                yield _audio.sublist(0, 4);
                throw const SocketException('injected interruption');
              })(),
              200,
              contentLength: _audio.length,
            );
          }
          return http.StreamedResponse(
            Stream.value(_audio.sublist(4)),
            206,
            contentLength: 4,
            headers: {'content-range': 'bytes 4-7/8'},
          );
        },
      );
      await downloader.enqueue(_track(size: 0));
      await downloader.waitForIdle();
      final failed = downloader.entries.single;
      expect(failed.totalBytes, _audio.length);
      expect(downloader.storageCommittedBytes, 4);
      await downloader.retry(failed.id);
      expect(downloader.entries.single.totalBytes, _audio.length);
      expect(downloader.storageCommittedBytes, _audio.length);
      await expectLater(
        downloader.enqueue(_track(id: '2')),
        _stateError(_quotaExceeded),
      );
      release.complete();
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    'promotion releases the reservation before completed publication',
    () async {
      final overrides = _PromotionOverrides();
      addTearDown(() {
        if (!overrides.release.isCompleted) overrides.release.complete();
      });
      await IOOverrides.runWithIOOverrides(() async {
        final downloader = manager(quota: _audio.length);
        await downloader.initialize();
        overrides.armed = true;
        await downloader.enqueue(_track());
        await overrides.promoted.future;
        expect(
          downloader.entries.single.status,
          OfflineDownloadStatus.verifying,
        );
        expect(downloader.storageCommittedBytes, _audio.length);
        await downloader.setStorageQuotaBytes(_audio.length);
        overrides.release.complete();
        await downloader.waitForIdle();
        expect(downloader.entries.single.isComplete, isTrue);
      }, overrides);
    },
  );

  test(
    'existing final audio and a resumable partial are both counted',
    () async {
      var requests = 0;
      final downloader = manager(
        quota: 16,
        handle: (_) async {
          if (++requests == 1) {
            return http.StreamedResponse(
              (() async* {
                yield _audio.sublist(0, 4);
                throw const SocketException('injected interruption');
              })(),
              200,
              contentLength: _audio.length,
            );
          }
          return http.StreamedResponse(
            Stream.value(_audio.sublist(4)),
            206,
            contentLength: 4,
            headers: {'content-range': 'bytes 4-7/8'},
          );
        },
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      await File(entry.filePath).writeAsBytes(_audio);
      await downloader.setStorageQuotaBytes(12);
      expect(downloader.storageCommittedBytes, 12);
      await expectLater(
        downloader.retry(entry.id),
        _stateError(_quotaExceeded),
      );
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(await File('${entry.filePath}.part').length(), 4);
      await downloader.setStorageQuotaBytes(16);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(downloader.storageCommittedBytes, _audio.length);
      expect(requests, 2);
    },
  );

  test(
    'a failure-cleanup scan error does not strand later queued downloads',
    () async {
      final storage = _ScanningDirectory(directory);
      var requests = 0;
      final downloader = manager(
        quota: 16,
        storage: storage,
        handle: (_) async {
          if (++requests == 1) {
            return http.StreamedResponse(
              (() async* {
                yield _audio.sublist(0, 4);
                storage.failNextScan = true;
                throw const SocketException('injected interruption');
              })(),
              200,
              contentLength: _audio.length,
            );
          }
          return http.StreamedResponse(
            Stream.value(_audio),
            200,
            contentLength: 8,
          );
        },
      );
      final result = await downloader.enqueueBatch([_track(), _track(id: '2')]);
      expect(result.accepted, 2);
      await downloader.waitForIdle();
      expect(downloader.entries.first.status, OfflineDownloadStatus.failed);
      expect(downloader.entries.last.isComplete, isTrue);
      expect(downloader.storageCommittedBytes, 12);
    },
  );
}
