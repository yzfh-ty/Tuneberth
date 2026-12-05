import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';

const _maximumCounter = 9007199254740991;

void main() {
  test(
    'v2 migration preserves exact scheduling payload and all user intents',
    () async {
      final fixture = await _IntentMigrationFixture.create();
      addTearDown(fixture.close);
      final payload = await fixture.write();
      final result = await fixture.migrate();

      expect(result.migrated, isTrue);
      expect(fixture.managerCalls, 1);
      expect(fixture.catalogCalls, 1);
      expect(fixture.catalog.single.id, 'offline:${fixture.rows.first['id']}');
      expect(fixture.active, fixture.target.path);
      expect(fixture.pending, isNull);
      expect(await fixture.manifest.readAsString(), payload);
      final targetPayload = await File(
        p.join(fixture.target.path, 'manifest.json'),
      ).readAsString();
      expect(targetPayload, payload);
      final saved = jsonDecode(targetPayload) as Map;
      expect(saved['intentCounter'], 20);
      expect(saved['executionCounter'], 20);
      expect(saved['scheduleRevision'], 99);
      expect(saved['scheduleAcknowledgedRevision'], 97);
      expect((saved['entries'] as List).map((e) => (e as Map)['intent']), [
        'running',
        'paused',
        'cancelled',
        'running',
      ]);
      expect(
        await File(
          p.join(fixture.target.path, '${fixture.rows.first['id']}.flac'),
        ).readAsBytes(),
        fixture.bytes,
      );
    },
  );

  test('v2 migration accepts inclusive counter limits and an unacknowledged schedule', () async {
    final fixture = await _IntentMigrationFixture.create();
    addTearDown(fixture.close);
    fixture.raw
      ..['intentCounter'] = _maximumCounter
      ..['executionCounter'] = _maximumCounter
      ..['scheduleRevision'] = _maximumCounter
      ..['scheduleAcknowledgedRevision'] = 0;
    fixture.rows.last
      ..['intentRevision'] = _maximumCounter
      ..['queueOrdinal'] = _maximumCounter
      ..['executionAttempt'] = _maximumCounter;
    final payload = await fixture.write();
    expect((await fixture.migrate()).migrated, isTrue);
    expect(
      await File(p.join(fixture.target.path, 'manifest.json')).readAsString(),
      payload,
    );
  });

  for (final key in [
    'intentCounter',
    'executionCounter',
    'scheduleRevision',
    'scheduleAcknowledgedRevision',
  ]) {
    for (final invalid in [null, -1, _maximumCounter + 1, '7', true, 1.5]) {
      test(
        'v2 migration rejects $key=$invalid without touching the source',
        () async {
          final fixture = await _IntentMigrationFixture.create();
          addTearDown(fixture.close);
          fixture.raw[key] = invalid;
          await fixture.expectRejected();
        },
      );
    }
  }

  for (final key in ['intentRevision', 'queueOrdinal', 'executionAttempt']) {
    for (final invalid in [null, -1, _maximumCounter + 1, '7', true, 1.5]) {
      test(
        'v2 migration rejects entry $key=$invalid before publication',
        () async {
          final fixture = await _IntentMigrationFixture.create();
          addTearDown(fixture.close);
          fixture.rows.last[key] = invalid;
          await fixture.expectRejected();
        },
      );
    }
  }

  final invalidSnapshots = <String, void Function(_IntentMigrationFixture)>{
    'zero scheduling revision': (f) => f.raw['scheduleRevision'] = 0,
    'ACK beyond revision': (f) => f.raw['scheduleAcknowledgedRevision'] = 100,
    'intent beyond allocated counter': (f) =>
        f.rows.last['intentRevision'] = 21,
    'attempt beyond allocated counter': (f) =>
        f.rows.last['executionAttempt'] = 21,
    'duplicate intent revisions': (f) =>
        f.rows[1]['intentRevision'] = f.rows.first['intentRevision'],
    'duplicate queue ordinals': (f) =>
        f.rows[1]['queueOrdinal'] = f.rows.first['queueOrdinal'],
    'unknown intent': (f) => f.rows.last['intent'] = 'removed',
    'active paused intent': (f) => f.rows.last['intent'] = 'paused',
    'active zero revision': (f) => f.rows.last['intentRevision'] = 0,
    'active zero queue': (f) => f.rows.last['queueOrdinal'] = 0,
    'paused running intent': (f) => f.rows[1]['intent'] = 'running',
    'cancelled running intent': (f) => f.rows[2]['intent'] = 'running',
    'queue beyond intent revision': (f) => f.rows[1]['queueOrdinal'] = 5,
    'zero revision with a queue': (f) => f.rows[1]['intentRevision'] = 0,
    'zero revision with an attempt': (f) => f.rows[1]
      ..['intentRevision'] = 0
      ..['queueOrdinal'] = 0,
    'system interruption on a paused entry': (f) =>
        f.rows[1]['systemInterrupted'] = true,
  };
  for (final invalid in invalidSnapshots.entries) {
    test('v2 migration fails closed on ${invalid.key}', () async {
      final fixture = await _IntentMigrationFixture.create();
      addTearDown(fixture.close);
      invalid.value(fixture);
      await fixture.expectRejected();
    });
  }
}

class _IntentMigrationFixture {
  _IntentMigrationFixture(this.root)
    : source = Directory(p.join(root.path, 'source')),
      target = Directory(p.join(root.path, 'target'));

  final Directory root;
  final Directory source;
  final Directory target;
  final bytes = List<int>.generate(32, (index) => index);
  final rows = <Map<String, Object?>>[];
  late final Map<String, Object?> raw;
  late final OfflineDirectoryCoordinator coordinator;
  OfflineDirectoryLease? lease;
  OfflineDirectoryPlan? pending;
  String? active;
  int managerCalls = 0;
  int catalogCalls = 0;
  List<MusicTrack> catalog = [];
  File get manifest => File(p.join(source.path, 'manifest.json'));

  static Future<_IntentMigrationFixture> create() async {
    final temporary = await Directory.systemTemp.createTemp(
      'tuneberth-intent-migration-',
    );
    final fixture = _IntentMigrationFixture(
      Directory(await temporary.resolveSymbolicLinks()),
    );
    await fixture.source.create();
    fixture.coordinator = OfflineDirectoryCoordinator(
      supportDirectory: Directory(p.join(fixture.root.path, 'support')),
      defaultDirectory: fixture.source,
    );
    final digest = sha1.convert(fixture.bytes).toString();
    for (final (index, status) in [
      'completed',
      'paused',
      'cancelled',
      'queued',
    ].indexed) {
      final cloudId = '115:$index';
      final id = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                'account',
                cloudId,
                digest,
                fixture.bytes.length,
                123,
              ]),
            ),
          )
          .toString();
      fixture.rows.add({
        'id': id,
        'account': 'account',
        'authorizationGeneration': 1,
        'status': status,
        'intent': switch (status) {
          'paused' => 'paused',
          'cancelled' => 'cancelled',
          _ => 'running',
        },
        'intentRevision': index + 3,
        'queueOrdinal': index == 3 ? 6 : index + 1,
        'executionAttempt': index == 3 ? 0 : index + 1,
        'systemInterrupted': status == 'queued',
        'received': status == 'completed' ? fixture.bytes.length : 0,
        'total': fixture.bytes.length,
        'sha1': status == 'completed' ? digest : '',
        'track': {
          'id': cloudId,
          'sourceId': 'cloud-$index',
          'title': '保留下载意图 $index',
          'extension': 'flac',
          'fileSize': fixture.bytes.length,
          'sha1': digest,
          'modifiedAt': 123,
        },
      });
    }
    fixture.raw = {
      'version': 2,
      'intentCounter': 20,
      'executionCounter': 20,
      'scheduleRevision': 99,
      'scheduleAcknowledgedRevision': 97,
      'entries': fixture.rows,
    };
    await File(p.join(fixture.source.path, '${fixture.rows.first['id']}.flac'))
        .writeAsBytes(fixture.bytes);
    return fixture;
  }

  Future<String> write() async {
    final payload = '${const JsonEncoder.withIndent('  ').convert(raw)}\n';
    await manifest.writeAsString(payload, flush: true);
    return payload;
  }

  Future<OfflineDirectoryStartup<OfflineDirectoryLease>> migrate() async {
    pending = await coordinator.plan(
      sourceDirectory: source,
      targetDirectory: target,
    );
    return coordinator.openForStartup<OfflineDirectoryLease>(
      activePath: active,
      pendingPlan: pending,
      saveActivePath: (value) async => active = value,
      clearPendingPlan: () async => pending = null,
      reconcileCatalog: (value) async {
        catalogCalls++;
        catalog = value;
      },
      openManager: (directory, value) async {
        managerCalls++;
        lease = value;
        return value;
      },
    );
  }

  Future<void> expectRejected() async {
    final payload = await write();
    await expectLater(migrate(), throwsA(isA<OfflineDirectoryException>()));
    expect(managerCalls, 0);
    expect(catalogCalls, 0);
    expect(active, isNull);
    expect(pending, isNotNull);
    expect(await manifest.readAsString(), payload);
    expect(await File(p.join(target.path, 'manifest.json')).exists(), isFalse);
    expect(
      await File(p.join(source.path, '${rows.first['id']}.flac')).readAsBytes(),
      bytes,
    );
  }

  Future<void> close() async {
    await lease?.release();
    await coordinator.close();
    await root.delete(recursive: true);
  }
}
