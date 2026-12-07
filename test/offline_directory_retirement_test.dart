import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Controlled native ACK/readback around the production preference adapter.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';
import 'package:tuneberth/features/offline/presentation/offline_directory_controller.dart';

const _directoryKey = 'tuneberth.offline.directory';

final class _Gate {
  _Gate() {
    addTearDown(open);
  }
  final entered = Completer<void>();
  final _release = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _release.future;
  }

  void open() {
    if (!_release.isCompleted) _release.complete();
  }
}

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();

  _Gate? nextDirectoryWrite;
  _Gate? nextRead;
  bool failReads = false;
  bool commitThenThrow = false;
  bool acknowledgeWithoutWriting = false;
  int directoryWrites = 0;
  int reads = 0;
  String? nativeDirectoryKey;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!key.endsWith(_directoryKey)) {
      return super.setValue(valueType, key, value);
    }
    nativeDirectoryKey = key;
    directoryWrites++;
    final gate = nextDirectoryWrite;
    nextDirectoryWrite = null;
    await gate?.hold();
    if (acknowledgeWithoutWriting) {
      acknowledgeWithoutWriting = false;
      return true;
    }
    final written = await super.setValue(valueType, key, value);
    if (commitThenThrow) {
      commitThenThrow = false;
      throw StateError('Native write ACK lost after commit');
    }
    return written;
  }

  @override
  Future<Map<String, Object>> getAll() async {
    reads++;
    final gate = nextRead;
    nextRead = null;
    await gate?.hold();
    if (failReads) throw StateError('Native preference read unavailable');
    return super.getAll();
  }

  Future<String?> savedConfiguration() async =>
      (await super.getAll())[nativeDirectoryKey] as String?;

  Future<void> replaceConfiguration(String value) async {
    final key = nativeDirectoryKey;
    if (key == null) throw StateError('Fixture has not saved a directory yet');
    await super.setValue('String', key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferencesStorePlatform previousStore;
  late _Store store;
  late Directory sandbox;
  late Directory support;
  late Directory source;
  late AppPreferences preferences;
  late OfflineDirectoryCoordinator coordinator;
  late OfflineDirectoryController controller;
  late List<OfflineDirectoryLease> leases;
  var managerCalls = 0;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    final temporary = await Directory.systemTemp.createTemp(
      'tuneberth-directory-retirement-',
    );
    sandbox = Directory(await temporary.resolveSymbolicLinks());
    support = Directory(p.join(sandbox.path, 'support'));
    source = Directory(p.join(support.path, 'offline_audio'));
    coordinator = OfflineDirectoryCoordinator(
      supportDirectory: support,
      defaultDirectory: source,
    );
    controller = OfflineDirectoryController(
      preferences: preferences,
      coordinator: coordinator,
      localLibraryRoots: () => const [],
    );
    leases = [];
    managerCalls = 0;
  });

  tearDown(() async {
    store.nextDirectoryWrite?.open();
    store.nextRead?.open();
    store.failReads = false;
    for (final lease in leases.reversed) {
      await lease.release();
    }
    await controller.close();
    await sandbox.delete(recursive: true);
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  Future<OfflineDirectoryLease> open({_Gate? managerGate}) =>
      controller.openAtStartup(
        reconcileCatalog: (_) async {},
        openManager: (directory, lease) async {
          managerCalls++;
          leases.add(lease);
          await managerGate?.hold();
          return lease;
        },
      );

  Directory lifecycleDirectory() =>
      Directory(p.join(support.path, 'offline-directory-transactions'));

  Future<void> turn() => Future<void>.delayed(Duration.zero);

  Future<void> expectLifecycleHeld() async {
    await expectLater(
      OfflineDirectoryLease.acquire(lifecycleDirectory()),
      throwsStateError,
    );
  }

  test('retirement rejects cold startup and new plan admission without acquiring a lock', () async {
    controller.beginRetirement();
    await expectLater(open(), throwsStateError);
    await expectLater(
      controller.selectParentDirectory(p.join(sandbox.path, 'late')),
      throwsStateError,
    );
    await expectLater(controller.restoreDefaultDirectory(), throwsStateError);
    await expectLater(controller.cancelPending(), throwsStateError);
    await controller.drainForRetirement();
    expect(managerCalls, 0);
    expect(store.directoryWrites, 0);
    expect(await source.exists(), isFalse);
    expect(await lifecycleDirectory().exists(), isFalse);
  });

  test(
    'drain owns a reentrant accepted startup and retains coordinator lock',
    () async {
      final gate = _Gate();
      final starting = open(managerGate: gate);
      await gate.entered.future;
      controller.beginRetirement();
      var drained = false;
      final drain = controller.drainForRetirement();
      expect(identical(drain, controller.drainForRetirement()), isTrue);
      unawaited(drain.then((_) => drained = true));
      await turn();
      expect(drained, isFalse);
      await expectLater(open(), throwsStateError);
      await expectLifecycleHeld();
      gate.open();
      await starting;
      await drain;
      expect(managerCalls, 1);
      await expectLifecycleHeld();
      for (final lease in leases) {
        await lease.release();
      }
      await controller.close();
      final next = await OfflineDirectoryLease.acquire(lifecycleDirectory());
      await next.release();
    },
  );

  test('startup preference ACK remains inside retirement drain', () async {
    final gate = _Gate();
    store.nextDirectoryWrite = gate;
    final starting = open();
    await gate.entered.future;
    controller.beginRetirement();
    var drained = false;
    final drain = controller.drainForRetirement().then((_) => drained = true);
    await turn();
    expect(drained, isFalse);
    expect(managerCalls, 0);
    gate.open();
    await starting;
    await drain;
    expect(managerCalls, 1);
    expect(controller.activePath, source.path);
    expect(
      (jsonDecode((await store.savedConfiguration())!) as Map)['activePath'],
      source.path,
    );
    await expectLifecycleHeld();
  });

  test(
    'synchronous busy notification cannot hide an accepted mutation from drain',
    () async {
      await open();
      final gate = _Gate();
      store.nextDirectoryWrite = gate;
      Future<void>? retirement;
      controller.addListener(() {
        if (controller.busy && retirement == null) {
          controller.beginRetirement();
          retirement = controller.drainForRetirement();
        }
      });
      final selecting = controller.selectParentDirectory(
        p.join(sandbox.path, 'accepted'),
      );
      await gate.entered.future;
      expect(retirement, isNotNull);
      var drained = false;
      unawaited(retirement!.then((_) => drained = true));
      await turn();
      expect(drained, isFalse);
      await expectLater(controller.cancelPending(), throwsStateError);
      gate.open();
      await selecting;
      await retirement;
      expect(controller.pendingPlan, isNotNull);
      expect(
        controller.pendingPlan!.targetPath,
        p.join(
          sandbox.path,
          'accepted',
          OfflineDirectoryCoordinator.managedDirectoryName,
        ),
      );
      final durable = jsonDecode((await store.savedConfiguration())!) as Map;
      expect((durable['pending'] as Map)['id'], controller.pendingPlan!.id);
      await expectLifecycleHeld();
    },
  );

  for (final committed in [true, false]) {
    test(
      'uncertain plan ACK ($committed) is reported and explicit drain never replays it',
      () async {
        await open();
        store.commitThenThrow = committed;
        store.acknowledgeWithoutWriting = !committed;
        await expectLater(
          controller.selectParentDirectory(p.join(sandbox.path, 'uncertain')),
          throwsStateError,
        );
        final writes = store.directoryWrites;
        final durable = await store.savedConfiguration();
        await expectLater(controller.drainForRetirement(), throwsStateError);
        expect(store.directoryWrites, writes);
        expect(controller.pendingPlan != null, committed);
        await controller.drainForRetirement();
        expect(store.directoryWrites, writes);
        expect(await store.savedConfiguration(), durable);
        await expectLifecycleHeld();
      },
    );
  }

  test(
    'durable readback ACK is awaited without releasing coordinator ownership',
    () async {
      await open();
      final gate = _Gate();
      store.nextRead = gate;
      var drained = false;
      final drain = controller.drainForRetirement().then((_) => drained = true);
      await gate.entered.future;
      await turn();
      expect(drained, isFalse);
      await expectLifecycleHeld();
      gate.open();
      await drain;
    },
  );

  test(
    'failed readback cannot certify retirement and explicit retry is read-only',
    () async {
      await open();
      final writes = store.directoryWrites;
      store.failReads = true;
      await expectLater(controller.drainForRetirement(), throwsStateError);
      expect(controller.configurationValid, isFalse);
      await expectLifecycleHeld();
      store.failReads = false;
      await controller.drainForRetirement();
      expect(controller.configurationValid, isTrue);
      expect(controller.activePath, source.path);
      expect(store.directoryWrites, writes);
      await expectLifecycleHeld();
    },
  );

  test('drain reloads the durable config rather than trusting the optimistic cache', () async {
    await open();
    final valid = (await store.savedConfiguration())!;
    await store.replaceConfiguration('{invalid');
    expect(controller.configurationValid, isTrue);
    await expectLater(controller.drainForRetirement(), throwsFormatException);
    expect(controller.configurationValid, isFalse);
    await expectLifecycleHeld();
    await store.replaceConfiguration(valid);
    await controller.drainForRetirement();
    expect(controller.configurationValid, isTrue);
    expect(controller.activePath, source.path);
  });
}
