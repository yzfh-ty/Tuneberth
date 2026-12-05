import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_promotion.dart';

final _bytes = <int>[
  ...ascii.encode('fLaC'),
  ...List<int>.generate(12284, (index) => index % 251),
];

void main() {
  for (final expectedHash in [true, false]) {
    for (final finalBody in [true, false]) {
      test(
        'migration preserves prepared ${expectedHash ? 'SHA-1' : 'size-only'} '
        '${finalBody ? 'final' : 'part without a Range checkpoint'} for explicit local recovery',
        () async {
          final fixture = await _Fixture.create();
          addTearDown(fixture.close);
          await fixture.seed(expectedHash: expectedHash, finalBody: finalBody);
          final sourceBytes = await fixture.body.readAsBytes();
          final sourceManifest = await fixture.manifest.readAsString();
          await fixture.plan();
          final startup = await fixture.open();

          expect(startup.migrated, isTrue);
          expect(fixture.active, fixture.target.path);
          expect(fixture.pending, isNull);
          expect(startup.warning, isNull);
          expect(startup.manager.completedTracks, isEmpty);
          expect(
            startup.manager.entries.single.status,
            OfflineDownloadStatus.failed,
          );
          expect(startup.manager.entries.single.receivedBytes, _bytes.length);
          expect(startup.manager.storageCommittedBytes, _bytes.length);
          expect(fixture.catalog, isEmpty);
          expect(fixture.sourceRequests, 0);
          expect(await fixture.body.readAsBytes(), sourceBytes);
          expect(await fixture.manifest.readAsString(), sourceManifest);
          final targetBody = File(
            p.join(fixture.target.path, p.basename(fixture.body.path)),
          );
          expect(await targetBody.readAsBytes(), sourceBytes);
          expect(
            await Directory(p.join(fixture.target.path, 'migration-recovery'))
                .exists(),
            isFalse,
          );

          await startup.manager.retry(fixture.id);
          await startup.manager.waitForIdle();
          final copy = startup.manager.completedTracks.single;
          expect(copy.id, 'offline:${fixture.id}');
          expect(p.dirname(copy.filePath), fixture.target.path);
          expect(await File(copy.filePath).readAsBytes(), sourceBytes);
          expect(fixture.catalog.single.id, copy.id);
          expect(startup.manager.storageCommittedBytes, _bytes.length);
          expect(fixture.sourceRequests, 0);
          final saved = jsonDecode(
            await File(p.join(fixture.target.path, 'manifest.json'))
                .readAsString(),
          ) as Map;
          final row = (saved['entries'] as List).single as Map;
          expect(row['promotion'], isNull);
          expect(row['sha1'], sha1.convert(_bytes).toString());
          expect(await fixture.body.readAsBytes(), sourceBytes);
        },
      );
    }
  }

  for (final status in [
    OfflineDownloadStatus.paused,
    OfflineDownloadStatus.cancelled,
  ]) {
    test(
      'migration retains ${status.name} intent until an explicit matching action',
      () async {
        final fixture = await _Fixture.create();
        addTearDown(fixture.close);
        await fixture.seed(
          expectedHash: false,
          finalBody: false,
          status: status,
        );
        await fixture.plan();
        final startup = await fixture.open();
        final manager = startup.manager;
        expect(startup.migrated, isTrue);
        expect(manager.entries.single.status, status);
        expect(manager.completedTracks, isEmpty);
        expect(fixture.catalog, isEmpty);
        expect(fixture.sourceRequests, 0);
        if (status == OfflineDownloadStatus.paused) {
          await manager.retry(fixture.id);
          expect(manager.entries.single.status, OfflineDownloadStatus.paused);
          await manager.resume(fixture.id);
        } else {
          await manager.retry(fixture.id);
        }
        await manager.waitForIdle();
        expect(manager.completedTracks.single.id, 'offline:${fixture.id}');
        expect(fixture.sourceRequests, 0);
      },
    );
  }

  test('a prepared full part uses its checksum while a stale Range sidecar is retained separately', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    await fixture.seed(expectedHash: false, finalBody: false);
    const staleMetadata = '{interrupted checkpoint';
    final sidecar = File('${fixture.body.path}.resume.json');
    await sidecar.writeAsString(staleMetadata, flush: true);
    await fixture.plan();
    final startup = await fixture.open();

    expect(startup.migrated, isTrue);
    expect(startup.warning, contains('恢复资料'));
    expect(startup.manager.entries.single.promotion, isNotNull);
    expect(startup.manager.completedTracks, isEmpty);
    expect(
      await File(p.join(fixture.target.path, p.basename(fixture.body.path)))
          .readAsBytes(),
      _bytes,
    );
    final retainedSidecar = File(
      p.join(
        fixture.target.path,
        'migration-recovery',
        p.basename(sidecar.path),
      ),
    );
    expect(await retainedSidecar.readAsString(), staleMetadata);
    expect(
      await File(p.join(fixture.target.path, p.basename(sidecar.path)))
          .exists(),
      isFalse,
    );
    expect(await sidecar.readAsString(), staleMetadata);
    await startup.manager.retry(fixture.id);
    await startup.manager.waitForIdle();
    expect(startup.manager.completedTracks.single.id, 'offline:${fixture.id}');
    expect(fixture.sourceRequests, 0);
  });

  for (final stage in ['filePublished', 'ready', 'catalogUpdated']) {
    test(
      'directory interruption at $stage retains prepared evidence on restart',
      () async {
        final fixture = await _Fixture.create();
        addTearDown(fixture.close);
        await fixture.seed(expectedHash: false, finalBody: false);
        final value = fixture.coordinator(
          onStage: (current) async {
            if (current == stage) throw const OfflineDirectoryInterrupted();
          },
        );
        await fixture.plan(value);
        await expectLater(
          fixture.open(value: value),
          throwsA(isA<OfflineDirectoryInterrupted>()),
        );
        await fixture.closeServices();

        final recovered = await fixture.open();
        expect(recovered.migrated, isTrue);
        expect(recovered.manager.completedTracks, isEmpty);
        expect(recovered.manager.entries.single.promotion, isNotNull);
        expect(fixture.sourceRequests, 0);
        await recovered.manager.retry(fixture.id);
        await recovered.manager.waitForIdle();
        expect(
          recovered.manager.completedTracks.single.sha1,
          sha1.convert(_bytes).toString(),
        );
        expect(await fixture.body.readAsBytes(), _bytes);
        expect(fixture.sourceRequests, 0);
      },
    );
  }

  test('failed target opening returns the original prepared store without publishing it', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    await fixture.seed(expectedHash: false, finalBody: false);
    await fixture.plan();
    var faults = 0;
    final startup = await fixture.open(
      failTargetOpen: () {
        faults++;
        return true;
      },
    );
    expect(faults, 1);
    expect(startup.migrated, isFalse);
    expect(startup.directory.path, fixture.source.path);
    expect(fixture.active, fixture.source.path);
    expect(fixture.pending, isNotNull);
    expect(startup.manager.completedTracks, isEmpty);
    expect(startup.manager.entries.single.promotion, isNotNull);
    expect(fixture.catalog, isEmpty);
    await startup.manager.retry(fixture.id);
    await startup.manager.waitForIdle();
    expect(
      p.dirname(startup.manager.completedTracks.single.filePath),
      fixture.source.path,
    );
    expect(fixture.sourceRequests, 0);
  });

  for (final damage in ['hash', 'size', 'extra-path']) {
    test(
      'invalid prepared $damage refuses migration before catalog or manager mutation',
      () async {
        final fixture = await _Fixture.create();
        addTearDown(fixture.close);
        await fixture.seed(expectedHash: true, finalBody: false);
        final row = fixture.row;
        final promotion = row['promotion'] as Map;
        if (damage == 'hash') promotion['sha1'] = '0' * 40;
        if (damage == 'size') promotion['size'] = _bytes.length - 1;
        if (damage == 'extra-path') promotion['path'] = '../external';
        await fixture.writeManifest();
        final original = await fixture.manifest.readAsString();
        await fixture.plan();

        await expectLater(
          fixture.open(),
          throwsA(isA<OfflineDirectoryException>()),
        );
        expect(fixture.managerOpens, 0);
        expect(fixture.catalogCalls, 0);
        expect(fixture.active, isNull);
        expect(fixture.pending, isNotNull);
        expect(await fixture.manifest.readAsString(), original);
        expect(await fixture.body.readAsBytes(), _bytes);
        expect(
          await File(p.join(fixture.target.path, 'manifest.json')).exists(),
          isFalse,
        );
      },
    );
  }

  test(
    'a same-size changed prepared body cannot be made trusted by migration',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      await fixture.seed(expectedHash: false, finalBody: false);
      final changed = List<int>.from(_bytes)..[20] ^= 0xff;
      await fixture.body.writeAsBytes(changed, flush: true);
      final original = await fixture.manifest.readAsString();
      await fixture.plan();

      await expectLater(
        fixture.open(),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(fixture.catalogCalls, 0);
      expect(fixture.managerOpens, 0);
      expect(await fixture.manifest.readAsString(), original);
      expect(await fixture.body.readAsBytes(), changed);
      expect(fixture.sourceRequests, 0);
    },
  );

  test(
    'a prepared body link is rejected without opening its destination',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      await fixture.seed(expectedHash: false, finalBody: false);
      final destination = File(
        p.join(fixture.root.path, 'external-audio.flac'),
      );
      await fixture.body.rename(destination.path);
      try {
        await Link(fixture.body.path).create(destination.path);
      } on FileSystemException catch (error) {
        if (Platform.isWindows && error.osError?.errorCode == 1314) {
          markTestSkipped(
            'Windows symlink creation requires optional privileges',
          );
          return;
        }
        rethrow;
      }
      final original = await fixture.manifest.readAsString();
      await fixture.plan();

      await expectLater(
        fixture.open(),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(fixture.catalogCalls, 0);
      expect(fixture.managerOpens, 0);
      expect(await fixture.manifest.readAsString(), original);
      expect(await destination.readAsBytes(), _bytes);
      expect(
        await FileSystemEntity.type(fixture.body.path, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(fixture.sourceRequests, 0);
    },
  );
}

final class _Fixture {
  _Fixture(this.root)
    : source = Directory(p.join(root.path, 'source')),
      target = Directory(p.join(root.path, 'external', 'Tuneberth离线音频')),
      support = Directory(p.join(root.path, 'support'));

  final Directory root;
  final Directory source;
  final Directory target;
  final Directory support;
  final _coordinators = <OfflineDirectoryCoordinator>[];
  final _managers = <OfflineDownloadManager>[];
  late Map<String, Object?> row;
  late String id;
  late File body;
  String? active;
  String? activeStoreId;
  OfflineDirectoryPlan? pending;
  List<MusicTrack> catalog = [];
  var catalogCalls = 0;
  var managerOpens = 0;
  var sourceRequests = 0;

  File get manifest => File(p.join(source.path, 'manifest.json'));

  static Future<_Fixture> create() async {
    final temp = await Directory.systemTemp.createTemp(
      'tuneberth-promotion-migration-',
    );
    return _Fixture(Directory(await temp.resolveSymbolicLinks()));
  }

  Future<void> seed({
    required bool expectedHash,
    required bool finalBody,
    OfflineDownloadStatus status = OfflineDownloadStatus.verifying,
  }) async {
    await source.create(recursive: true);
    final digest = sha1.convert(_bytes).toString();
    final expected = expectedHash ? digest : '';
    id = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'account',
              '115:prepared',
              expected,
              _bytes.length,
              123,
            ]),
          ),
        )
        .toString();
    row = {
      'id': id,
      'account': 'account',
      'status': status.name,
      'received': _bytes.length,
      'total': _bytes.length,
      'sha1': '',
      'promotion': OfflinePromotion(
        attempt: 'a' * 32,
        size: _bytes.length,
        sha1: digest,
      ).encode(),
      'track': {
        'id': '115:prepared',
        'sourceId': 'source',
        'title': '已校验但尚未发布',
        'extension': 'flac',
        'fileSize': _bytes.length,
        'sha1': expected,
        'modifiedAt': 123,
      },
    };
    body = File(p.join(source.path, '$id.flac${finalBody ? '' : '.part'}'));
    await body.writeAsBytes(_bytes, flush: true);
    await writeManifest();
  }

  Future<void> writeManifest() => manifest.writeAsString(
    jsonEncode({
      'version': 1,
      'entries': [row],
    }),
    flush: true,
  );

  OfflineDirectoryCoordinator coordinator({
    Future<void> Function(String)? onStage,
  }) {
    final value = OfflineDirectoryCoordinator(
      supportDirectory: support,
      defaultDirectory: source,
      onStage: onStage,
    );
    _coordinators.add(value);
    return value;
  }

  Future<void> plan([OfflineDirectoryCoordinator? value]) async {
    pending = await (value ?? coordinator()).plan(
      sourceDirectory: source,
      targetDirectory: target,
    );
  }

  Future<OfflineDirectoryStartup<OfflineDownloadManager>> open({
    OfflineDirectoryCoordinator? value,
    bool Function()? failTargetOpen,
  }) {
    final owner = value ?? coordinator();
    return owner.openForStartup(
      activePath: active,
      activeStoreId: activeStoreId,
      pendingPlan: pending,
      saveActivePath: (path) async {
        active = path;
        activeStoreId = await owner.storeIdForDirectory(Directory(path));
      },
      clearPendingPlan: () async => pending = null,
      reconcileCatalog: (tracks) async {
        catalogCalls++;
        catalog = tracks;
      },
      openManager: (directory, lease) async {
        managerOpens++;
        if (directory.path == target.path &&
            (failTargetOpen?.call() ?? false)) {
          throw const FileSystemException('injected target startup failure');
        }
        final manager = OfflineDownloadManager(
          directory: directory,
          resolveSource: (_, _) async {
            sourceRequests++;
            throw StateError('A verified prepared body must not request a URL');
          },
          accountId: () => 'account',
          sessionEpoch: () => 1,
          directoryLease: lease,
          requireCatalogSync: true,
          onCompletedTracksChanged: (tracks) async {
            catalogCalls++;
            catalog = tracks;
          },
        );
        _managers.add(manager);
        await manager.initialize();
        return manager;
      },
    );
  }

  Future<void> closeServices() async {
    for (final manager in _managers.reversed) {
      await manager.close();
    }
    _managers.clear();
    for (final value in _coordinators.reversed) {
      await value.close();
    }
    _coordinators.clear();
  }

  Future<void> close() async {
    await closeServices();
    await root.delete(recursive: true);
  }
}
