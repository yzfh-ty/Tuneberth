import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_runtime_activity.dart';

void main() {
  test('native reference is acknowledged before dispatch and retained through download handoff', () async {
    final reports = <bool>[];
    final acquire = Completer<void>();
    final release = Completer<void>();
    final entered = Completer<void>();
    final finish = Completer<void>();
    final activity = OwnerRuntimeActivity(
      report: (active) {
        reports.add(active);
        return active ? acquire.future : release.future;
      },
      onFailure: () => fail('Unexpected native failure'),
    );
    final dispatch = activity.run(() async {
      entered.complete();
      await finish.future;
      activity.setDownloadsActive(true);
      return 42;
    });
    await Future<void>.delayed(Duration.zero);
    expect(reports, [true]);
    expect(entered.isCompleted, isFalse);
    acquire.complete();
    await entered.future;
    finish.complete();
    expect(await dispatch, 42);
    expect(reports, [true]);
    activity.setDownloadsActive(false);
    var drained = false;
    final draining = activity.flush().then((_) => drained = true);
    await Future<void>.delayed(Duration.zero);
    expect(reports, [true, false]);
    expect(drained, isFalse);
    release.complete();
    await draining;
  });

  test(
    'a short download cannot overtake a pending native acquisition',
    () async {
      final reports = <bool>[];
      final acquire = Completer<void>();
      final activity = OwnerRuntimeActivity(
        report: (active) async {
          reports.add(active);
          if (active) await acquire.future;
        },
        onFailure: () => fail('Unexpected native failure'),
      );
      activity.setDownloadsActive(true);
      activity.setDownloadsActive(false);
      await Future<void>.delayed(Duration.zero);
      expect(reports, [true]);
      acquire.complete();
      await activity.flush();
      expect(reports, [true, false]);
    },
  );

  test(
    'overlapping account and download work release only their final reference',
    () async {
      final reports = <bool>[];
      final first = Completer<void>();
      final second = Completer<void>();
      final activity = OwnerRuntimeActivity(
        report: (active) async => reports.add(active),
        onFailure: () => fail('Unexpected native failure'),
      );
      final a = activity.run(() => first.future);
      final b = activity.run(() => second.future);
      await Future<void>.delayed(Duration.zero);
      first.complete();
      await a;
      expect(reports, [true]);
      second.complete();
      await b;
      expect(reports, [true, false]);
    },
  );

  test('failed native acquisition prevents work and permanently fences acknowledgements', () async {
    var failures = 0;
    var ran = false;
    final activity = OwnerRuntimeActivity(
      report: (_) async => throw StateError('Native is unavailable'),
      onFailure: () => failures++,
    );
    await expectLater(
      activity.run(() async => ran = true),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(ran, isFalse);
    expect(failures, 1);
    await expectLater(
      activity.flush(),
      throwsA(isA<OwnerUnavailableException>()),
    );
  });
}
