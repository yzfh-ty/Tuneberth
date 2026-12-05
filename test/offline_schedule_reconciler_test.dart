import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/offline/data/offline_schedule_reconciler.dart';
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';

void main() {
  group('durable schedule snapshot', () {
    test(
      'canonical ordered immutable snapshot round-trips without authority',
      () {
        final source = [_target('later', 12), _target('first', 3)];
        final snapshot = OfflineScheduleSnapshot(revision: 20, targets: source);
        source.clear();
        expect(snapshot.targets.map((target) => target.entryId), [
          'first',
          'later',
        ]);
        expect(() => snapshot.targets.clear(), throwsUnsupportedError);
        final restored = OfflineScheduleSnapshot.fromJson(
          jsonDecode(jsonEncode(snapshot.toJson())),
        );
        expect(restored.revision, 20);
        expect(restored.hasSameTargets(snapshot), isTrue);
        expect(restored.targets.first.authorizationGeneration, 7);
        expect(snapshot.toJson().keys, ['revision', 'targets']);
        expect(snapshot.targets.first.toJson().keys, [
          'entryId',
          'intentRevision',
          'queueOrdinal',
          'accountId',
          'authorizationGeneration',
        ]);
      },
    );

    test('empty replacement durably withdraws previous jobs', () {
      final empty = OfflineScheduleSnapshot.fromJson({
        'revision': OfflineScheduleSnapshot.maximumCounter,
        'targets': <Object?>[],
      });
      expect(empty.targets, isEmpty);
      expect(empty.revision, OfflineScheduleSnapshot.maximumCounter);
      expect(
        empty.hasSameTargets(OfflineScheduleSnapshot(revision: 1, targets: [])),
        isTrue,
      );
    });

    test('corrupt counter, identity and unexpected fields fail closed', () {
      final valid = _snapshot(9).toJson();
      for (final revision in [
        0,
        -1,
        OfflineScheduleSnapshot.maximumCounter + 1,
        1.0,
        '9',
        null,
      ]) {
        expect(
          () => OfflineScheduleSnapshot.fromJson({
            ...valid,
            'revision': revision,
          }),
          throwsFormatException,
        );
      }
      for (final invalid in <Object?>[
        null,
        [],
        {...valid, 'extra': true},
        {'revision': 9},
        {'revision': 9, 'targets': 'wrong'},
      ]) {
        expect(
          () => OfflineScheduleSnapshot.fromJson(invalid),
          throwsFormatException,
        );
      }
      final target = _target('entry', 1).toJson();
      for (final invalid in <Map<String, Object?>>[
        {...target, 'entryId': ''},
        {...target, 'accountId': 'account\nother'},
        {...target, 'intentRevision': 0},
        {...target, 'queueOrdinal': -1},
        {...target, 'authorizationGeneration': 0},
        {...target, 'authorizationGeneration': '7'},
        {...target, 'url': 'not allowed'},
      ]) {
        expect(
          () => OfflineScheduleTarget.fromJson(invalid),
          throwsFormatException,
        );
      }
    });

    test('duplicate task or queue identity is rejected before delivery', () {
      for (final targets in [
        [_target('same', 1), _target('same', 2)],
        [_target('first', 1), _target('other', 1)],
      ]) {
        expect(
          () => OfflineScheduleSnapshot(revision: 1, targets: targets),
          throwsArgumentError,
        );
        expect(
          () => OfflineScheduleSnapshot.fromJson({
            'revision': 1,
            'targets': targets.map((target) => target.toJson()).toList(),
          }),
          throwsFormatException,
        );
      }
    });
  });

  group('schedule outbox reconciliation', () {
    test(
      'repair reinstalls acknowledged current state without a second ACK',
      () async {
        final store = _Store(_snapshot(7))..acknowledgedRevision = 7;
        final scheduler = _Scheduler();
        final reconciler = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
          readCurrentSchedule: () async => store.latest!,
        );
        await reconciler.repair();
        expect(scheduler.deliveries.map((value) => value.revision), [7]);
        expect(store.acknowledgements, isEmpty);
        await reconciler.close();
      },
    );

    test('a commit arriving during repair is delivered before the shared flight ends', () async {
      final store = _Store(_snapshot(1))..acknowledgedRevision = 1;
      final scheduler = _Scheduler();
      final entered = Completer<void>();
      final release = Completer<void>();
      scheduler.onReplace = (snapshot) async {
        if (snapshot.revision == 1) {
          entered.complete();
          await release.future;
        }
      };
      final reconciler = OfflineScheduleReconciler(
        store: store,
        scheduler: scheduler,
        readCurrentSchedule: () async => store.latest!,
      );
      final repair = reconciler.repair();
      await entered.future;
      store.commit(_snapshot(2));
      final delivery = reconciler.invalidate();
      expect(identical(repair, delivery), isTrue);
      release.complete();
      await repair;
      expect(scheduler.deliveries.map((value) => value.revision), [1, 2]);
      expect(store.acknowledgements, [2]);
      await reconciler.close();
    });

    test(
      'registration failure leaves durable work for an explicit retry',
      () async {
        final store = _Store(_snapshot(1));
        final scheduler = _Scheduler()
          ..onReplace = (_) async => throw StateError('native unavailable');
        final reconciler = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        await expectLater(reconciler.reconcile(), throwsStateError);
        expect(scheduler.deliveries.map((entry) => entry.revision), [1]);
        expect(store.acknowledgedRevision, 0);
        expect((await store.readPendingSchedule())?.revision, 1);
        scheduler.onReplace = null;
        await reconciler.reconcile();
        expect(scheduler.deliveries.map((entry) => entry.revision), [1, 1]);
        expect(store.acknowledgedRevision, 1);
        await reconciler.close();
      },
    );

    test(
      'restart delivers accepted registration again after lost durable ACK',
      () async {
        final store = _Store(_snapshot(10))..failNextAcknowledgement = true;
        final scheduler = _Scheduler();
        final first = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        await expectLater(first.reconcile(), throwsStateError);
        expect(scheduler.registeredRevision, 10);
        expect(store.acknowledgedRevision, 0);
        await first.close();

        final restarted = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        await restarted.reconcile();
        expect(scheduler.deliveries.map((entry) => entry.revision), [10, 10]);
        expect(store.acknowledgedRevision, 10);
        expect(await store.readPendingSchedule(), isNull);
        await restarted.close();
      },
    );

    test(
      'crash before delivery is repaired from the committed latest snapshot',
      () async {
        final store = _Store(_snapshot(11));
        store.commit(_snapshot(12, ids: ['replacement']));
        final scheduler = _Scheduler();
        final afterCrash = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        await afterCrash.reconcile();
        expect(scheduler.deliveries.map((entry) => entry.revision), [12]);
        expect(scheduler.registeredTargets.single.entryId, 'replacement');
        expect(store.acknowledgedRevision, 12);
        await afterCrash.close();
      },
    );

    test(
      'late old registration ACK cannot erase a newer pause or removal',
      () async {
        final store = _Store(_snapshot(21));
        final entered = Completer<void>();
        final release = Completer<void>();
        final scheduler = _Scheduler()
          ..onReplace = (snapshot) async {
            if (snapshot.revision == 21) {
              entered.complete();
              await release.future;
            }
          };
        final reconciler = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        final running = reconciler.reconcile();
        await entered.future;
        store.commit(OfflineScheduleSnapshot(revision: 22, targets: []));
        final invalidation = reconciler.invalidate();
        expect(identical(running, invalidation), isTrue);
        release.complete();
        await running;
        expect(scheduler.deliveries.map((entry) => entry.revision), [21, 22]);
        expect(store.acknowledgements, [21, 22]);
        expect(store.acknowledgedRevision, 22);
        expect(scheduler.registeredTargets, isEmpty);
        await reconciler.close();
      },
    );

    test(
      'new work wakes a flight whose final empty read is already in progress',
      () async {
        final store = _Store(null);
        final entered = Completer<void>();
        final release = Completer<void>();
        var blockEmptyRead = true;
        store.onRead = (snapshot) async {
          if (snapshot == null && blockEmptyRead) {
            blockEmptyRead = false;
            entered.complete();
            await release.future;
          }
          return snapshot;
        };
        final scheduler = _Scheduler();
        final reconciler = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        final running = reconciler.reconcile();
        await entered.future;
        store.commit(_snapshot(31));
        expect(identical(reconciler.invalidate(), running), isTrue);
        release.complete();
        await running;
        expect(scheduler.registeredRevision, 31);
        expect(store.acknowledgedRevision, 31);
        await reconciler.close();
      },
    );

    test(
      'new work immediately after idle creates the next delivery flight',
      () async {
        final store = _Store(null);
        final scheduler = _Scheduler();
        final reconciler = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        final first = reconciler.reconcile();
        await first;
        store.commit(_snapshot(32));
        final second = reconciler.invalidate();
        expect(identical(first, second), isFalse);
        await second;
        expect(scheduler.registeredRevision, 32);
        await reconciler.close();
      },
    );

    test(
      'concurrent callers share one flight and close drains its native ACK',
      () async {
        final store = _Store(_snapshot(41));
        final entered = Completer<void>();
        final release = Completer<void>();
        final scheduler = _Scheduler()
          ..onReplace = (_) async {
            entered.complete();
            await release.future;
          };
        final reconciler = OfflineScheduleReconciler(
          store: store,
          scheduler: scheduler,
        );
        final running = reconciler.reconcile();
        expect(identical(running, reconciler.reconcile()), isTrue);
        expect(identical(running, reconciler.invalidate()), isTrue);
        await entered.future;
        var closed = false;
        final closing = reconciler.close();
        expect(identical(closing, reconciler.close()), isTrue);
        final observedClose = closing.then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        await expectLater(reconciler.invalidate(), throwsStateError);
        release.complete();
        await observedClose;
        expect(closed, isTrue);
        expect(scheduler.deliveries, hasLength(1));
        expect(store.acknowledgedRevision, 41);
        // Reconciler close does not dispose another owner's resources.
        store.commit(_snapshot(42));
        expect((await store.readPendingSchedule())?.revision, 42);
      },
    );

    test('close propagates an already accepted registration failure', () async {
      final store = _Store(_snapshot(50));
      final entered = Completer<void>();
      final release = Completer<void>();
      final scheduler = _Scheduler()
        ..onReplace = (_) async {
          entered.complete();
          await release.future;
          throw StateError('registration uncertain');
        };
      final reconciler = OfflineScheduleReconciler(
        store: store,
        scheduler: scheduler,
      );
      final running = reconciler.reconcile();
      final failedRunning = expectLater(running, throwsStateError);
      await entered.future;
      final closing = reconciler.close();
      final failedClose = expectLater(closing, throwsStateError);
      release.complete();
      await Future.wait([failedRunning, failedClose]);
      expect(store.acknowledgedRevision, 0);
      expect(scheduler.deliveries, hasLength(1));
    });
  });
}

OfflineScheduleTarget _target(String id, int order) => OfflineScheduleTarget(
  entryId: id,
  intentRevision: order,
  queueOrdinal: order,
  accountId: 'account',
  authorizationGeneration: 7,
);

OfflineScheduleSnapshot _snapshot(
  int revision, {
  List<String> ids = const ['entry'],
}) => OfflineScheduleSnapshot(
  revision: revision,
  targets: [
    for (var index = 0; index < ids.length; index++)
      _target(ids[index], index + 1),
  ],
);

/// Simulates the same durable latest-state/ACK semantics required of the real
/// manifest store, retaining state across reconciler instances.
final class _Store implements OfflineScheduleStore {
  _Store(this.latest);

  OfflineScheduleSnapshot? latest;
  int acknowledgedRevision = 0;
  final acknowledgements = <int>[];
  bool failNextAcknowledgement = false;
  Future<OfflineScheduleSnapshot?> Function(OfflineScheduleSnapshot?)? onRead;

  void commit(OfflineScheduleSnapshot snapshot) {
    if (snapshot.revision <= (latest?.revision ?? 0)) {
      throw StateError('Expected monotonic schedule commit');
    }
    latest = snapshot;
  }

  @override
  Future<OfflineScheduleSnapshot?> readPendingSchedule() async {
    final current = latest;
    final pending = current != null && current.revision > acknowledgedRevision
        ? current
        : null;
    return onRead?.call(pending) ?? pending;
  }

  @override
  Future<void> acknowledgeSchedule(int revision) async {
    acknowledgements.add(revision);
    if (failNextAcknowledgement) {
      failNextAcknowledgement = false;
      throw StateError('Disk acknowledgement failed');
    }
    if (revision > (latest?.revision ?? 0)) {
      throw StateError('Cannot acknowledge a future schedule');
    }
    if (revision > acknowledgedRevision) acknowledgedRevision = revision;
  }
}

/// Models a platform's durable idempotent replacement, rather than treating a
/// duplicate delivery as another independent job.
final class _Scheduler implements OfflineDownloadScheduler {
  final deliveries = <OfflineScheduleSnapshot>[];
  int registeredRevision = 0;
  List<OfflineScheduleTarget> registeredTargets = [];
  Future<void> Function(OfflineScheduleSnapshot)? onReplace;

  @override
  Future<void> replace(OfflineScheduleSnapshot snapshot) async {
    deliveries.add(snapshot);
    await onReplace?.call(snapshot);
    if (snapshot.revision < registeredRevision) {
      throw StateError('Stale native schedule');
    }
    registeredRevision = snapshot.revision;
    registeredTargets = snapshot.targets;
  }
}
