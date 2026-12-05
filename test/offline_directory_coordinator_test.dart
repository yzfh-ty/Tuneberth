import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';
import 'package:tuneberth/features/offline/data/offline_partial_file.dart';

final _audio = List<int>.generate(8192, (i) => i % 251);

void main() {
  late Directory sandbox;
  late Directory support;
  late Directory source;
  late Directory target;
  late List<OfflineDirectoryCoordinator> coordinators;
  late List<OfflineDirectoryLease> leases;
  String? active;
  OfflineDirectoryPlan? pending;
  String? activeStoreId;
  List<MusicTrack> catalog = [];
  var catalogCalls = 0;
  var managerCalls = 0;
  var hasExistingOfflineTracks = false;

  OfflineDirectoryCoordinator coordinator({
    Future<void> Function(String)? stage,
    Future<int?> Function(Directory)? capacity,
  }) {
    final value = OfflineDirectoryCoordinator(
      supportDirectory: support,
      defaultDirectory: source,
      onStage: stage,
      availableBytes: capacity,
    );
    coordinators.add(value);
    return value;
  }

  Future<Map<String, Object?>> seed({
    String status = 'completed',
    String cloudId = '115:song',
    bool hasBody = true,
    bool published = true,
  }) async {
    await source.create(recursive: true);
    final digest = sha1.convert(_audio).toString();
    final id = sha256
        .convert(
          utf8.encode(
            jsonEncode(['account', cloudId, digest, _audio.length, 123]),
          ),
        )
        .toString();
    final row = <String, Object?>{
      'id': id,
      'account': 'account',
      'status': status,
      'received': published ? _audio.length : 0,
      'total': _audio.length,
      'sha1': published ? digest : '',
      'track': {
        'id': cloudId,
        'sourceId': 'cloud-song',
        'title': '跨目录保留身份',
        'extension': 'flac',
        'fileSize': _audio.length,
        'sha1': digest,
        'modifiedAt': 123,
        'coverPath': p.join(support.path, 'cover.jpg'),
      },
    };
    final manifest = File(p.join(source.path, 'manifest.json'));
    final rows = await manifest.exists()
        ? (jsonDecode(await manifest.readAsString()) as Map)['entries'] as List
        : <Object?>[];
    rows.add(row);
    await manifest.writeAsString(jsonEncode({'version': 1, 'entries': rows}));
    if (hasBody) {
      await File(p.join(source.path, '$id.flac')).writeAsBytes(_audio);
    }
    return row;
  }

  Future<OfflineDirectoryStartup<OfflineDirectoryLease>> open(
    OfflineDirectoryCoordinator value, {
    Future<void> Function(String)? save,
    Future<void> Function()? clear,
    Future<void> Function(List<MusicTrack>)? sync,
    Future<OfflineDirectoryLease> Function(Directory, OfflineDirectoryLease)?
    manager,
  }) => value.openForStartup(
    activePath: active,
    activeStoreId: activeStoreId,
    hasExistingOfflineTracks: hasExistingOfflineTracks,
    pendingPlan: pending,
    saveActivePath:
        save ??
        (path) async {
          active = path;
          activeStoreId = await value.storeIdForDirectory(Directory(path));
        },
    clearPendingPlan:
        clear ??
        () async {
          pending = null;
        },
    reconcileCatalog:
        sync ??
        (tracks) async {
          catalogCalls++;
          catalog = tracks;
        },
    openManager:
        manager ??
        (directory, lease) async {
          managerCalls++;
          leases.add(lease);
          return lease;
        },
  );

  Future<void> stop() async {
    for (final lease in leases.reversed) {
      await lease.release();
    }
    leases.clear();
    for (final value in coordinators.reversed) {
      await value.close();
    }
  }

  setUp(() async {
    final temporary = await Directory.systemTemp.createTemp(
      'tuneberth-directory-',
    );
    // Windows may return a temp ancestor with different casing from its real
    // path. Derive every fixture path from the same canonical root as leases.
    sandbox = Directory(await temporary.resolveSymbolicLinks());
    support = Directory(p.join(sandbox.path, 'support'));
    source = Directory(p.join(sandbox.path, 'default-offline'));
    target = Directory(p.join(sandbox.path, 'external', 'Tuneberth离线音频'));
    coordinators = [];
    leases = [];
    active = null;
    activeStoreId = null;
    pending = null;
    catalog = [];
    catalogCalls = 0;
    managerCalls = 0;
    hasExistingOfflineTracks = false;
  });

  tearDown(() async {
    await stop();
    await sandbox.delete(recursive: true);
  });

  test(
    'virgin default creates a marked store and transfers the exact lease',
    () async {
      final result = await open(coordinator());
      expect(result.directory.path, source.path);
      expect(result.manager.isReleased, isFalse);
      expect(
        await File(p.join(source.path, OfflineDirectoryCoordinator.markerName))
            .exists(),
        isTrue,
      );
      await expectLater(
        OfflineDirectoryLease.acquire(source),
        throwsStateError,
      );
      expect(catalogCalls, 0);
    },
  );

  test(
    'missing explicit active directory never invokes manager or empty catalog',
    () async {
      active = target.path;
      await expectLater(
        open(coordinator()),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(await target.exists(), isFalse);
      expect(managerCalls, 0);
      expect(catalogCalls, 0);
    },
  );

  test('source corruption stops startup before catalog publication', () async {
    await seed();
    await File(p.join(source.path, 'manifest.json')).writeAsString('{torn');
    await expectLater(
      open(coordinator()),
      throwsA(isA<OfflineDirectoryException>()),
    );
    expect(catalogCalls, 0);
    expect(managerCalls, 0);
    expect(
      await File(p.join(source.path, 'manifest.json')).readAsString(),
      '{torn',
    );
  });

  for (final generation in [null, 1, 9007199254740991]) {
    test(
      'migration preserves nullable authorization generation $generation and stable content identity',
      () async {
        final row = await seed();
        row['authorizationGeneration'] = generation;
        final manifest = File(p.join(source.path, 'manifest.json'));
        final before = jsonEncode({
          'version': 1,
          'entries': [row],
        });
        await manifest.writeAsString(before);
        final value = coordinator();
        pending = await value.plan(
          sourceDirectory: source,
          targetDirectory: target,
        );
        final result = await open(value);
        expect(result.migrated, isTrue);
        expect(catalog.single.id, 'offline:${row['id']}');
        expect(
          catalog.single.filePath,
          p.join(target.path, '${row['id']}.flac'),
        );
        expect(
          await File(p.join(target.path, 'manifest.json')).readAsString(),
          before,
        );
        final moved = jsonDecode(
          await File(p.join(target.path, 'manifest.json')).readAsString(),
        ) as Map;
        expect(
          (moved['entries'] as List).single['authorizationGeneration'],
          generation,
        );
        expect(await manifest.readAsString(), before);
        expect(
          await File(p.join(target.path, '${row['id']}.flac')).readAsBytes(),
          _audio,
        );
      },
    );
  }

  for (final invalid in [
    0,
    -1,
    9007199254740992,
    '7',
    1.5,
    true,
    <String, Object?>{},
  ]) {
    test(
      'invalid durable authorization generation $invalid preserves index and blocks startup',
      () async {
        final row = await seed();
        row['authorizationGeneration'] = invalid;
        final manifest = File(p.join(source.path, 'manifest.json'));
        final before = jsonEncode({
          'version': 1,
          'entries': [row],
        });
        await manifest.writeAsString(before);
        await expectLater(
          open(coordinator()),
          throwsA(isA<OfflineDirectoryException>()),
        );
        expect(catalogCalls, 0);
        expect(managerCalls, 0);
        expect(await manifest.readAsString(), before);
        expect(
          await File(p.join(source.path, '${row['id']}.flac')).readAsBytes(),
          _audio,
        );
      },
    );
  }

  for (final digest in ['', 'a' * 39]) {
    final description = digest.isEmpty ? 'empty' : 'invalid';
    test(
      'ordinary startup rejects $description completed digest before manager or catalog',
      () async {
        await seed();
        await open(coordinator());
        await stop();
        final manifest = File(p.join(source.path, 'manifest.json'));
        final decoded = jsonDecode(await manifest.readAsString()) as Map;
        final entry = (decoded['entries'] as List).single as Map;
        entry['sha1'] = digest;
        final damagedIndex = jsonEncode(decoded);
        await manifest.writeAsString(damagedIndex);
        catalogCalls = 0;
        managerCalls = 0;

        await expectLater(
          open(coordinator()),
          throwsA(isA<OfflineDirectoryException>()),
        );

        expect(catalogCalls, 0);
        expect(managerCalls, 0);
        expect(await manifest.readAsString(), damagedIndex);
      },
    );
  }

  test(
    'Windows missing drive fails allowMissing canonicalization promptly',
    () async {
      Directory? absentDrive;
      for (var code = 'Z'.codeUnitAt(0); code >= 'A'.codeUnitAt(0); code--) {
        final drive = Directory('${String.fromCharCode(code)}:\\');
        final exists = await drive.exists().timeout(
          const Duration(milliseconds: 250),
          onTimeout: () => true,
        );
        if (!exists) {
          absentDrive = drive;
          break;
        }
      }
      if (absentDrive == null) {
        markTestSkipped('No missing drive letter is available on this machine');
        return;
      }

      await expectLater(
        OfflineDirectoryLease.canonicalize(
          Directory(p.join(absentDrive.path, 'Tuneberth_missing_drive_test')),
          allowMissing: true,
        ).timeout(const Duration(seconds: 2)),
        throwsA(isA<FileSystemException>()),
      );
    },
    skip: !Platform.isWindows,
  );

  test('fresh bootstrap is recoverable when active preference acknowledgement fails', () async {
    final first = coordinator();
    await expectLater(
      open(
        first,
        save: (path) async {
          active = path;
          activeStoreId = await first.storeIdForDirectory(Directory(path));
          throw const FileSystemException(
            'lost first preference acknowledgement',
          );
        },
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await File(p.join(source.path, 'manifest.json')).exists(), isTrue);
    await stop();
    final result = await open(coordinator());
    expect(result.directory.path, source.path);
  });

  test(
    'store marker replacement at the same path never publishes another store',
    () async {
      await seed();
      final first = coordinator();
      await open(first);
      await stop();
      final marker = File(
        p.join(source.path, OfflineDirectoryCoordinator.markerName),
      );
      await marker.writeAsString(
        jsonEncode({'version': 1, 'storeId': 'f' * 32}),
      );
      catalogCalls = 0;
      managerCalls = 0;
      await expectLater(
        open(coordinator()),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(catalogCalls, 0);
      expect(managerCalls, 0);
    },
  );

  test(
    'marked default missing its manifest keeps catalog relationships untouched',
    () async {
      await seed();
      await open(coordinator());
      await stop();
      active = null; // Also cover the legacy null-active preference path.
      await File(p.join(source.path, 'manifest.json')).delete();
      catalogCalls = 0;
      managerCalls = 0;
      await expectLater(
        open(coordinator()),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(catalogCalls, 0);
      expect(managerCalls, 0);
    },
  );

  test(
    'missing default index with existing database tracks is not a virgin store',
    () async {
      hasExistingOfflineTracks = true;
      await expectLater(
        open(coordinator()),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(catalogCalls, 0);
      expect(managerCalls, 0);
    },
  );

  test('ordinary startup leaves missing verified bodies available for repair placeholders', () async {
    final row = await seed();
    await File(p.join(source.path, '${row['id']}.flac')).delete();
    final result = await open(coordinator());
    expect(result.directory.path, source.path);
    expect(managerCalls, 1);
  });

  test('planning rejects same root, containment, disk roots and local scan overlap', () async {
    await seed();
    final value = coordinator();
    for (final directory in [
      source,
      source.parent,
      Directory(p.join(source.path, 'child')),
      Directory(p.rootPrefix(source.path)),
    ]) {
      await expectLater(
        value.plan(sourceDirectory: source, targetDirectory: directory),
        throwsA(anything),
      );
    }
    await expectLater(
      value.plan(
        sourceDirectory: source,
        targetDirectory: target,
        localLibraryRoots: [target.parent.path],
      ),
      throwsA(isA<OfflineDirectoryException>()),
    );
  });

  test(
    'planning rejects stranger nonempty targets without modifying their data',
    () async {
      await seed();
      await target.create(recursive: true);
      final stranger = File(p.join(target.path, 'personal.flac'));
      await stranger.writeAsString('do not touch');
      await expectLater(
        coordinator().plan(sourceDirectory: source, targetDirectory: target),
        throwsA(isA<OfflineDirectoryException>()),
      );
      expect(await stranger.readAsString(), 'do not touch');
    },
  );

  test(
    'migration preserves body, IDs, metadata, orphan bodies, backup and source',
    () async {
      final row = await seed();
      final orphanName = '${'f' * 64}.mp3';
      await File(p.join(source.path, orphanName)).writeAsBytes([7, 8, 9]);
      await File(p.join(source.path, 'manifest.corrupt.123.json'))
          .writeAsString('recovery bytes');
      final before = await File(p.join(source.path, 'manifest.json'))
          .readAsString();
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      expect(active, isNull);
      expect(catalogCalls, 0);
      final result = await open(value);
      expect(result.migrated, isTrue);
      expect(result.retainedSourcePath, source.path);
      expect(active, target.path);
      expect(pending, isNull);
      expect(catalog.single.id, 'offline:${row['id']}');
      expect(catalog.single.filePath, p.join(target.path, '${row['id']}.flac'));
      expect(catalog.single.coverPath, p.join(support.path, 'cover.jpg'));
      expect(
        await File(p.join(target.path, '${row['id']}.flac')).readAsBytes(),
        _audio,
      );
      expect(await File(p.join(target.path, orphanName)).readAsBytes(), [
        7,
        8,
        9,
      ]);
      expect(
        await File(p.join(target.path, 'manifest.corrupt.123.json'))
            .readAsString(),
        'recovery bytes',
      );
      expect(
        await File(p.join(source.path, 'manifest.json')).readAsString(),
        before,
      );
      expect(
        await File(p.join(source.path, '${row['id']}.flac')).readAsBytes(),
        _audio,
      );
      await expectLater(
        OfflineDirectoryLease.acquire(target),
        throwsStateError,
      );
      // Lifecycle remains locked until dependency disposal, not just init.
      await expectLater(open(coordinator()), throwsStateError);
    },
  );

  test(
    'previously verified failed placeholders stay in full catalog snapshot',
    () async {
      final row = await seed(status: 'failed', hasBody: false);
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      await open(value);
      expect(catalog.single.id, 'offline:${row['id']}');
      expect(catalog.single.filePath, p.join(target.path, '${row['id']}.flac'));
    },
  );

  test(
    'corrupt completed content fails without calling catalog or manager',
    () async {
      final row = await seed();
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      await File(p.join(source.path, '${row['id']}.flac'))
          .writeAsBytes(List.filled(_audio.length, 0));
      await expectLater(open(value), throwsA(isA<OfflineDirectoryException>()));
      expect(catalogCalls, 0);
      expect(managerCalls, 0);
      expect(active, isNull);
    },
  );

  test(
    'validated partial copies only promised prefix and leaves source tail',
    () async {
      final row = await seed(
        status: 'failed',
        hasBody: false,
        published: false,
      );
      final part = File(p.join(source.path, '${row['id']}.flac.part'));
      final writer = OfflinePartialFile(
        part: part,
        identity: row['id'] as String,
        expectedSize: _audio.length,
        hasExpectedSha1: true,
        maximumBytes: 16384,
      );
      await writer.begin(
        total: _audio.length,
        entityValidator: null,
        append: false,
      );
      await writer.append(_audio.sublist(0, 1024), checkCurrent: () {});
      await writer.close(preserve: true);
      await part.writeAsBytes([91, 92, 93], mode: FileMode.append);
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      await open(value);
      expect(
        await File(p.join(target.path, p.basename(part.path))).readAsBytes(),
        _audio.sublist(0, 1024),
      );
      expect(await part.length(), 1027);
      expect(catalog, isEmpty);
    },
  );

  test(
    'corrupt checkpoint block is never reused or deleted from source',
    () async {
      final row = await seed(
        status: 'failed',
        hasBody: false,
        published: false,
      );
      final part = File(p.join(source.path, '${row['id']}.flac.part'));
      final writer = OfflinePartialFile(
        part: part,
        identity: row['id'] as String,
        expectedSize: _audio.length,
        hasExpectedSha1: true,
        maximumBytes: 16384,
      );
      await writer.begin(
        total: _audio.length,
        entityValidator: null,
        append: false,
      );
      await writer.append(_audio.sublist(0, 1024), checkCurrent: () {});
      await writer.close(preserve: true);
      await part.writeAsBytes(List.filled(1024, 0));
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      final result = await open(value);
      expect(result.migrated, isFalse);
      expect(result.warning, contains('断点'));
      expect(await part.length(), 1024);
      expect(
        await File(p.join(target.path, p.basename(part.path))).exists(),
        isFalse,
      );
    },
  );

  test('target lock conflict falls back to protected source', () async {
    await seed();
    final value = coordinator();
    pending = await value.plan(
      sourceDirectory: source,
      targetDirectory: target,
    );
    final other = await OfflineDirectoryLease.acquire(target);
    leases.add(other);
    final result = await open(value);
    expect(result.migrated, isFalse);
    expect(result.directory.path, source.path);
    expect(pending, isNotNull);
    expect(active, isNull);
  });

  test(
    'insufficient known capacity retains pending plan and original store',
    () async {
      await seed();
      final value = coordinator(capacity: (_) async => 1);
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      final result = await open(value);
      expect(result.migrated, isFalse);
      expect(result.warning, contains('空间不足'));
      expect(catalogCalls, 0);
      expect(pending, isNotNull);
    },
  );

  test(
    'catalog failure after durable intent restores source complete stable IDs',
    () async {
      final row = await seed();
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      var calls = 0;
      final result = await open(
        value,
        sync: (tracks) async {
          calls++;
          catalog = tracks; // Model a commit whose acknowledgement was lost.
          if (calls == 1) throw const FileSystemException('injected');
        },
      );
      expect(result.migrated, isFalse);
      expect(active, source.path);
      expect(catalog.single.id, 'offline:${row['id']}');
      expect(catalog.single.filePath, p.join(source.path, '${row['id']}.flac'));
      expect(pending, isNotNull);
    },
  );

  test(
    'ambiguous preference failure restores both DB paths and active root',
    () async {
      await seed();
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      var targetFailures = 0;
      final savedPaths = <String>[];
      final result = await open(
        value,
        save: (path) async {
          savedPaths.add(path);
          active = path;
          if (path == target.path) {
            targetFailures++;
            throw const FileSystemException('lost preference acknowledgement');
          }
        },
      );
      expect(targetFailures, 1);
      expect(savedPaths, [target.path, source.path]);
      expect(result.directory.path, source.path);
      expect(active, source.path);
      expect(catalog.single.filePath, startsWith(source.path));
    },
  );

  test(
    'target initialize failure rolls back before opening source manager',
    () async {
      await seed();
      final value = coordinator();
      pending = await value.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      var targetFailures = 0;
      final openedPaths = <String>[];
      final result = await open(
        value,
        manager: (directory, lease) async {
          openedPaths.add(directory.path);
          if (directory.path == target.path) {
            targetFailures++;
            await lease.release();
            throw const FileSystemException(
              'target manager initialization failed',
            );
          }
          leases.add(lease);
          return lease;
        },
      );
      expect(targetFailures, 1);
      expect(openedPaths, [target.path, source.path]);
      expect(result.directory.path, source.path);
      expect(active, source.path);
      expect(catalog.single.filePath, startsWith(source.path));
    },
  );

  for (final stage in [
    'preparing',
    'fileFlushed',
    'filePublished',
    'ready',
    'catalogIntent',
    'catalogUpdated',
    'activeIntent',
    'activeUpdated',
    'managerOpening',
    'managerConfirmed',
  ]) {
    test(
      'crash at $stage resumes without changing source or stable IDs',
      () async {
        final row = await seed();
        final first = coordinator(
          stage: (current) async {
            if (current == stage) throw const OfflineDirectoryInterrupted();
          },
        );
        pending = await first.plan(
          sourceDirectory: source,
          targetDirectory: target,
        );
        await expectLater(
          open(first),
          throwsA(isA<OfflineDirectoryInterrupted>()),
        );
        await stop();
        final recovered = await open(coordinator());
        expect(recovered.directory.path, target.path);
        expect(active, target.path);
        expect(pending, isNull);
        expect(catalog.single.id, 'offline:${row['id']}');
        expect(
          catalog.single.filePath,
          p.join(target.path, '${row['id']}.flac'),
        );
        expect(
          await File(p.join(source.path, '${row['id']}.flac')).readAsBytes(),
          _audio,
        );
      },
    );
  }

  test('live target updates after final acknowledgement failure stay authoritative', () async {
    await seed();
    final first = coordinator();
    pending = await first.plan(
      sourceDirectory: source,
      targetDirectory: target,
    );
    final startup = await open(
      first,
      clear: () async {
        throw const FileSystemException('pending preference unavailable');
      },
    );
    expect(startup.migrated, isTrue);
    expect(startup.warning, isNotNull);
    final current = File(p.join(target.path, 'manifest.json'));
    final parsed = jsonDecode(await current.readAsString()) as Map;
    final original = (parsed['entries'] as List).single as Map;
    // This new failed verified placeholder has no source counterpart and may
    // already have favorites/history relations. An obsolete source replay must
    // never delete it after a pending acknowledgement failure.
    final track = Map<String, Object?>.from(original['track'] as Map)
      ..['id'] = '115:new-target-only';
    final newId = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'account',
              track['id'],
              track['sha1'],
              track['fileSize'],
              track['modifiedAt'],
            ]),
          ),
        )
        .toString();
    (parsed['entries'] as List).add({
      ...original,
      'id': newId,
      'status': 'failed',
      'track': track,
    });
    await current.writeAsString(jsonEncode(parsed));
    await stop();
    final recovered = await open(coordinator());
    expect(recovered.directory.path, target.path);
    expect(catalog.map((track) => track.id), contains('offline:$newId'));
    expect(
      catalog.every((track) => track.filePath.startsWith(target.path)),
      isTrue,
    );
  });

  test('unavailable authoritative target after handoff preserves DB without source replay', () async {
    await seed();
    final first = coordinator();
    pending = await first.plan(
      sourceDirectory: source,
      targetDirectory: target,
    );
    await open(
      first,
      clear: () async {
        throw const FileSystemException('pending unavailable');
      },
    );
    final savedCatalog = catalog;
    await stop();
    await target.rename('${target.path}.unmounted');
    catalogCalls = 0;
    await expectLater(open(coordinator()), throwsA(anything));
    expect(catalogCalls, 0);
    expect(identical(catalog, savedCatalog), isTrue);
    expect(active, target.path);
  });

  test(
    'cancel after preparation abandons journal and retains staged/source audio',
    () async {
      final row = await seed();
      final first = coordinator(
        stage: (stage) async {
          if (stage == 'ready') throw const OfflineDirectoryInterrupted();
        },
      );
      pending = await first.plan(
        sourceDirectory: source,
        targetDirectory: target,
      );
      final originalPlan = pending!;
      await expectLater(
        open(first),
        throwsA(isA<OfflineDirectoryInterrupted>()),
      );
      await stop();
      final next = coordinator();
      await next.cancelPending(originalPlan);
      pending = null;
      final result = await open(next);
      expect(result.directory.path, source.path);
      expect(
        await File(p.join(target.path, '${row['id']}.flac')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(source.path, '${row['id']}.flac')).exists(),
        isTrue,
      );
    },
  );

  test('source resumed after a failed commit requires a new plan instead of stale replay', () async {
    await seed();
    final first = coordinator();
    pending = await first.plan(
      sourceDirectory: source,
      targetDirectory: target,
    );
    var calls = 0;
    await open(
      first,
      sync: (_) async {
        if (++calls == 1) {
          throw const FileSystemException('catalog unavailable');
        }
      },
    );
    await stop();
    await seed(cloudId: '115:added-after-fallback');
    final currentManifest = await File(p.join(source.path, 'manifest.json'))
        .readAsString();
    final next = coordinator();
    final recovered = await open(next);
    expect(recovered.directory.path, source.path);
    expect(recovered.warning, contains('取消'));
    expect(active, source.path);
    expect(
      await File(p.join(source.path, 'manifest.json')).readAsString(),
      currentManifest,
    );
    await next.cancelPending(pending!);
    pending = null;
  });
}
