import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_graph_cleanup.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/features/library/data/android_audio_open.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

final class _Session implements SystemMediaSession {
  int closes = 0;
  void Function()? onClose;

  @override
  void bindControls(SystemMediaControls controls) {}

  @override
  Future<void> updateMetadata(MusicTrack? track) async {}

  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {}

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}

  @override
  Future<void> dispose() async {
    closes++;
    onClose?.call();
  }
}

final class _Inbox implements AndroidAudioOpenConnection {
  final _requests = StreamController<AndroidAudioOpenRequest>();
  int closes = 0;
  final enteredClose = Completer<void>();
  final allowClose = Completer<void>();

  @override
  Stream<AndroidAudioOpenRequest> get requests => _requests.stream;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> refresh() async {}

  @override
  Future<void> acknowledge(String requestId) async {}

  @override
  Future<bool> pickAudioFiles() async => false;

  @override
  Future<void> dispose() async {
    closes++;
    if (!enteredClose.isCompleted) enteredClose.complete();
    await allowClose.future;
    await _requests.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'process shutdown waits until its builder stops acquiring resources',
    () async {
      final process = AppProcessServices(
        createMediaSession: () async => _Session(),
      );
      var rollbacks = 0;
      final construction = process.retainGraphConstruction(
        () async => rollbacks++,
      );
      var closed = false;
      final closing = process.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(rollbacks, 0);
      expect(closed, isFalse);
      expect(construction.complete, throwsStateError);
      await construction.rollback();
      await closing;
      expect(rollbacks, 1);
      expect(closed, isTrue);
    },
  );

  test(
    'failed construction retains exact rollback before process service release',
    () async {
      final actual = _Session();
      final process = AppProcessServices(
        createMediaSession: () async => actual,
      );
      final lease = await process.acquireMediaSession();
      await lease.dispose();
      var allowRollback = false;
      var rollbacks = 0;
      final construction = process.retainGraphConstruction(() async {
        rollbacks++;
        if (!allowRollback) {
          throw StateError('Native graph release is unconfirmed');
        }
      });
      await expectLater(construction.rollback(), throwsStateError);
      expect(
        () => process.retainGraphConstruction(() async {}),
        throwsStateError,
      );
      await expectLater(process.close(), throwsStateError);
      expect(rollbacks, 2);
      expect(actual.closes, 0);
      allowRollback = true;
      await process.close();
      await process.close();
      expect(rollbacks, 3);
      expect(actual.closes, 1);
    },
  );

  test(
    'synchronously closing inbox factory cannot escape final process disposal',
    () async {
      final actual = _Inbox();
      Future<void>? closing;
      var creations = 0;
      late AppProcessServices process;
      process = AppProcessServices(
        createMediaSession: () async => _Session(),
        createAndroidAudioOpen: () {
          creations++;
          closing = process.close();
          return actual;
        },
      );
      expect(process.acquireAndroidAudioOpen, throwsStateError);
      await actual.enteredClose.future;
      var closed = false;
      unawaited(closing!.then((_) => closed = true));
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(creations, 1);
      actual.allowClose.complete();
      await closing;
      await process.close();
      expect(actual.closes, 1);
      expect(process.acquireAndroidAudioOpen, throwsStateError);
    },
  );

  test('failed graph cleanup retries exact rollback without closing process services', () async {
    final actual = _Session();
    final process = AppProcessServices(createMediaSession: () async => actual);
    final initialLease = await process.acquireMediaSession();
    await initialLease.dispose();
    var allowRollback = false;
    var rollbacks = 0;
    Future<void>? reentered;
    var retrying = false;
    final entered = Completer<void>();
    final release = Completer<void>();
    final construction = process.retainGraphConstruction(() async {
      rollbacks++;
      if (retrying) {
        reentered = process.retryFailedGraphCleanup();
        if (!entered.isCompleted) entered.complete();
        await release.future;
      }
      if (!allowRollback) throw StateError('Native release is unconfirmed');
    });
    await expectLater(construction.rollback(), throwsStateError);
    retrying = true;
    final first = process.retryFailedGraphCleanup();
    final firstFailure = expectLater(first, throwsStateError);
    await entered.future;
    expect(identical(first, reentered), isTrue);
    expect(identical(first, process.retryFailedGraphCleanup()), isTrue);
    expect(
      () => process.retainGraphConstruction(() async {}),
      throwsStateError,
    );
    release.complete();
    await firstFailure;
    expect(rollbacks, 2);
    expect(actual.closes, 0);
    expect(
      () => process.retainGraphConstruction(() async {}),
      throwsStateError,
    );

    allowRollback = true;
    await process.retryFailedGraphCleanup();
    expect(rollbacks, 3);
    final next = process.retainGraphConstruction(() async {});
    next.complete();
    final replacementLease = await process.acquireMediaSession();
    await replacementLease.dispose();
    expect(actual.closes, 0);
    await process.close();
    expect(actual.closes, 1);
    await expectLater(process.retryFailedGraphCleanup(), throwsStateError);
  });

  test(
    'failed cleanup cannot interrupt an acquiring builder or retire a resident',
    () async {
      final process = AppProcessServices(
        createMediaSession: () async => _Session(),
      );
      var rollbacks = 0;
      var retirements = 0;
      final construction = process.retainGraphConstruction(
        () async => rollbacks++,
      );
      await expectLater(process.retryFailedGraphCleanup(), throwsStateError);
      expect(rollbacks, 0);
      final resident = construction.completeRetained(() async => retirements++);
      await process.retryFailedGraphCleanup();
      expect(rollbacks, 0);
      expect(retirements, 0);
      expect(
        () => process.retainGraphConstruction(() async {}),
        throwsStateError,
      );
      resident.release();
      await process.close();
    },
  );

  test('final shutdown waits a cleanup retry before releasing native process services', () async {
    final actual = _Session();
    final process = AppProcessServices(createMediaSession: () async => actual);
    final lease = await process.acquireMediaSession();
    await lease.dispose();
    final entered = Completer<void>();
    final release = Completer<void>();
    var rollbacks = 0;
    final construction = process.retainGraphConstruction(() async {
      rollbacks++;
      if (rollbacks == 1) throw StateError('First cleanup failed');
      entered.complete();
      await release.future;
    });
    await expectLater(construction.rollback(), throwsStateError);
    final retry = process.retryFailedGraphCleanup();
    final retryResult = expectLater(retry, throwsStateError);
    await entered.future;
    var closed = false;
    final closing = process.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(actual.closes, 0);
    release.complete();
    await retryResult;
    await closing;
    expect(rollbacks, 2);
    expect(actual.closes, 1);
  });

  test(
    'failed optional media initialization does not strand process shutdown',
    () async {
      var creations = 0;
      final process = AppProcessServices(
        createMediaSession: () async {
          creations++;
          throw StateError('No native session was transferred');
        },
      );
      await expectLater(process.acquireMediaSession(), throwsStateError);
      await expectLater(process.acquireMediaSession(), throwsStateError);
      expect(creations, 1);
      await process.close();
      await process.close();
      expect(creations, 1);
    },
  );

  test('native service synchronous close reentry shares the installed process future', () async {
    final actual = _Session();
    final process = AppProcessServices(createMediaSession: () async => actual);
    final lease = await process.acquireMediaSession();
    await lease.dispose();
    Future<void>? reentered;
    actual.onClose = () => reentered = process.close();
    final closing = process.close();
    await closing;
    expect(identical(closing, reentered), isTrue);
    expect(actual.closes, 1);
  });

  for (final failingNative in ['engine', 'nativeAudio']) {
    test(
      '$failingNative rollback failure retains reader descriptor and graph stores',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'tuneberth-rollback-reader-',
        );
        final reader = await (await File(
          '${directory.path}/audio.bin',
        ).writeAsBytes([19, 27])).open();
        var readerOpen = true;
        addTearDown(() async {
          if (readerOpen) await reader.close();
          await directory.delete(recursive: true);
        });
        var failNative = true;
        final attempts = <String, int>{};
        void count(String name) =>
            attempts.update(name, (value) => value + 1, ifAbsent: () => 1);
        Future<void> closeNative(String name) async {
          count(name);
          // A still-owned native reader must retain access to its descriptor
          // across a failed shutdown and the later explicit cleanup retry.
          await reader.setPosition(0);
          expect(await reader.readByte(), 19);
          if (failNative && name == failingNative) {
            throw StateError('Injected $name disposal failure');
          }
        }

        final cleanup = AppGraphCleanup();
        cleanup.library = () => count('library');
        cleanup.engine = () => closeNative('engine');
        cleanup.nativeAudio = () => closeNative('nativeAudio');
        cleanup.saf = () async {
          count('saf');
          await reader.close();
          readerOpen = false;
        };
        cleanup.gateway = () => count('gateway');
        cleanup.owner = () => count('owner');
        cleanup.database = () => count('database');
        await expectLater(cleanup.close(), throwsStateError);
        expect(attempts['library'], 1);
        expect(attempts['saf'], isNull);
        expect(attempts['gateway'], isNull);
        expect(attempts['owner'], isNull);
        expect(attempts['database'], isNull);
        await reader.setPosition(1);
        expect(await reader.readByte(), 27);
        failNative = false;
        await cleanup.close();
        await cleanup.close();
        expect(attempts[failingNative], 2);
        expect(
          attempts[failingNative == 'engine' ? 'nativeAudio' : 'engine'],
          1,
        );
        expect(attempts['library'], 1);
        for (final name in ['saf', 'gateway', 'owner', 'database']) {
          expect(attempts[name], 1);
        }
        await expectLater(
          reader.readByte(),
          throwsA(isA<FileSystemException>()),
        );
      },
    );
  }

  test(
    'construction rollback and cleanup register shared futures before reentry',
    () async {
      final process = AppProcessServices(
        createMediaSession: () async => _Session(),
      );
      final cleanup = AppGraphCleanup();
      Future<void>? reenteredCleanup;
      Future<void>? reenteredConstruction;
      var releases = 0;
      late AppGraphConstruction construction;
      cleanup.engine = () {
        releases++;
        reenteredCleanup = cleanup.close();
        reenteredConstruction = construction.rollback();
      };
      construction = process.retainGraphConstruction(cleanup.close);
      final rollback = construction.rollback();
      await rollback;
      expect(identical(rollback, reenteredConstruction), isTrue);
      expect(identical(cleanup.close(), reenteredCleanup), isTrue);
      expect(releases, 1);
      await process.close();
    },
  );

  test(
    'failed producer drain retains native players and downstream stores',
    () async {
      var allowDrain = false;
      final calls = <String>[];
      final cleanup = AppGraphCleanup();
      cleanup.downloads = () {
        calls.add('downloads');
        if (!allowDrain) {
          throw StateError('An accepted catalog writer is active');
        }
      };
      cleanup.library = () => calls.add('library');
      cleanup.engine = () => calls.add('engine');
      cleanup.nativeAudio = () => calls.add('nativeAudio');
      cleanup.saf = () => calls.add('saf');
      cleanup.database = () => calls.add('database');
      await expectLater(cleanup.close(), throwsStateError);
      expect(calls, ['downloads', 'library']);
      allowDrain = true;
      await cleanup.close();
      expect(calls, [
        'downloads',
        'library',
        'downloads',
        'engine',
        'nativeAudio',
        'saf',
        'database',
      ]);
    },
  );

  test(
    'unconfirmed playback drain retains native readers until explicit retry',
    () async {
      var failPlayback = true;
      final calls = <String>[];
      final cleanup = AppGraphCleanup();
      cleanup.library = () => calls.add('library');
      cleanup.playback = () {
        calls.add('playback');
        if (failPlayback) {
          throw StateError('An accepted playback operation is unconfirmed');
        }
      };
      cleanup.playbackDrainConfirmed = () => false;
      cleanup.crossfade = () => calls.add('crossfade');
      cleanup.engine = () => calls.add('engine');
      cleanup.nativeAudio = () => calls.add('nativeAudio');
      cleanup.saf = () => calls.add('saf');
      cleanup.database = () => calls.add('database');
      await expectLater(cleanup.close(), throwsStateError);
      expect(calls, ['library', 'playback']);
      // Omitting the predicate must retain the same conservative boundary.
      cleanup.playbackDrainConfirmed = null;
      await expectLater(cleanup.close(), throwsStateError);
      expect(calls, ['library', 'playback', 'playback']);
      failPlayback = false;
      await cleanup.close();
      expect(calls, [
        'library',
        'playback',
        'playback',
        'playback',
        'crossfade',
        'engine',
        'nativeAudio',
        'saf',
        'database',
      ]);
    },
  );

  test('confirmed optional media failure retires native players but retains reader dependencies', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth-rollback-media-reader-',
    );
    final reader = await (await File(
      '${directory.path}/audio.bin',
    ).writeAsBytes([41])).open();
    var readerOpen = true;
    addTearDown(() async {
      if (readerOpen) await reader.close();
      await directory.delete(recursive: true);
    });
    var failOptionalMedia = true;
    final calls = <String>[];
    final cleanup = AppGraphCleanup();
    cleanup.playback = () {
      calls.add('playback');
      if (failOptionalMedia) {
        throw StateError('Only the final OS media clear is unconfirmed');
      }
    };
    cleanup.playbackDrainConfirmed = () => true;
    cleanup.engine = () => calls.add('engine');
    cleanup.nativeAudio = () => calls.add('nativeAudio');
    cleanup.saf = () async {
      calls.add('saf');
      await reader.close();
      readerOpen = false;
    };
    cleanup.owner = () => calls.add('owner');
    cleanup.database = () => calls.add('database');
    await expectLater(cleanup.close(), throwsStateError);
    expect(calls, ['playback', 'engine', 'nativeAudio']);
    expect(await reader.readByte(), 41);
    failOptionalMedia = false;
    await cleanup.close();
    await cleanup.close();
    expect(calls, [
      'playback',
      'engine',
      'nativeAudio',
      'playback',
      'saf',
      'owner',
      'database',
    ]);
    await expectLater(reader.readByte(), throwsA(isA<FileSystemException>()));
  });
}
