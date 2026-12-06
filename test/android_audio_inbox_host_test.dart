import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_audio_inbox_host.dart';
import 'package:tuneberth/features/library/data/android_audio_open.dart';

const _channel = MethodChannel(AndroidAudioOpen.channelName);
const _codec = StandardMethodCodec();

Map<String, Object?> _request(String id) => {
  'id': id,
  'action': 'android.intent.action.VIEW',
  'uris': ['content://test.documents/document/$id'],
  'persistedUris': ['content://test.documents/document/$id'],
};

Future<void> _turn() => Future<void>.delayed(Duration.zero);

final class _ReentrantConnection implements AndroidAudioOpenConnection {
  _ReentrantConnection() {
    controller = StreamController<AndroidAudioOpenRequest>(
      sync: true,
      onCancel: () {
        cancellations++;
        onCancel?.call();
      },
    );
  }

  late final StreamController<AndroidAudioOpenRequest> controller;
  void Function()? onCancel;
  void Function()? onDispose;
  Future<bool> Function()? onPick;
  int cancellations = 0;
  int disposals = 0;
  int failingDisposals = 0;

  @override
  Stream<AndroidAudioOpenRequest> get requests => controller.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> refresh() async {}
  @override
  Future<void> acknowledge(String requestId) async {}
  @override
  Future<bool> pickAudioFiles() => onPick?.call() ?? Future.value(false);
  @override
  Future<void> dispose() {
    disposals++;
    onDispose?.call();
    if (failingDisposals > 0) {
      failingDisposals--;
      return Future.error(StateError('Native inbox disposal is unconfirmed'));
    }
    return controller.close();
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AndroidAudioInboxHost host;
  late List<Map<String, Object?>> pending;
  late List<MethodCall> calls;
  late List<StreamSubscription<AndroidAudioOpenRequest>> subscriptions;
  var failAcknowledgement = false;
  Completer<void>? acknowledgeGate;
  Completer<void>? acknowledgeReached;
  Completer<void>? pickerGate;
  Completer<void>? pickerReached;

  Future<void> wake() async {
    final completed = Completer<void>();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      AndroidAudioOpen.channelName,
      _codec.encodeMethodCall(const MethodCall('pendingChanged')),
      (_) => completed.complete(),
    );
    await completed.future;
  }

  List<AndroidAudioOpenRequest> listen(AndroidAudioInboxLease lease) {
    final received = <AndroidAudioOpenRequest>[];
    subscriptions.add(lease.requests.listen(received.add));
    return received;
  }

  setUp(() {
    pending = [];
    calls = [];
    subscriptions = [];
    failAcknowledgement = false;
    acknowledgeGate = null;
    acknowledgeReached = null;
    pickerGate = null;
    pickerReached = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      calls.add(call);
      switch (call.method) {
        case 'pendingRequests':
          return pending.toList();
        case 'acknowledgeRequest':
          if (!(acknowledgeReached?.isCompleted ?? true)) {
            acknowledgeReached!.complete();
          }
          await acknowledgeGate?.future;
          if (failAcknowledgement) {
            throw PlatformException(code: 'INBOX_WRITE_FAILED');
          }
          pending.removeWhere(
            (request) => request['id'] == (call.arguments as Map)['id'],
          );
          return null;
        case 'pickAudioFiles':
          if (!(pickerReached?.isCompleted ?? true)) pickerReached!.complete();
          await pickerGate?.future;
          return false;
      }
      return null;
    });
    host = AndroidAudioInboxHost(connection: AndroidAudioOpen());
  });

  tearDown(() async {
    if (acknowledgeGate != null && !acknowledgeGate!.isCompleted) {
      acknowledgeGate!.complete();
    }
    if (pickerGate != null && !pickerGate!.isCompleted) pickerGate!.complete();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    await host.close();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test('the replacement must initialize and listen before queued work is delivered', () async {
    final first = host.acquire();
    expect(host.acquire, throwsStateError);
    final received = listen(first);
    await first.initialize();
    await first.dispose();
    pending.add(_request('during-maintenance'));
    await wake();
    expect(received, isEmpty);
    expect(calls.where((call) => call.method == 'acknowledgeRequest'), isEmpty);

    final second = host.acquire();
    await second.initialize();
    expect(pending, hasLength(1));
    final replacement = listen(second);
    await _turn();
    expect(replacement.map((request) => request.id), ['during-maintenance']);
    expect(replacement.single.recovered, isFalse);
    await second.refresh();
    expect(replacement, hasLength(1));
    await second.acknowledge(replacement.single.id);
    expect(pending, isEmpty);
  });

  test('an unconfirmed handled receipt is retried across leases without redelivery', () async {
    pending.add(_request('handled-once'));
    final first = host.acquire();
    final received = listen(first);
    await first.initialize();
    await _turn();
    expect(received, hasLength(1));
    failAcknowledgement = true;
    await expectLater(
      first.acknowledge('handled-once'),
      throwsA(isA<AndroidAudioOpenException>()),
    );
    await first.dispose();
    final second = host.acquire();
    final replacement = listen(second);
    await second.initialize();
    await wake();
    await _turn();
    expect(replacement, isEmpty);
    expect(pending, hasLength(1));
    failAcknowledgement = false;
    await second.refresh();
    expect(pending, isEmpty);
    expect(replacement, isEmpty);
    // A stale native snapshot still cannot turn a confirmed receipt into audio.
    pending.add(_request('handled-once'));
    await wake();
    await _turn();
    expect(replacement, isEmpty);
  });

  test('abandoned delivery is recovered while an undelivered arrival keeps its original intent', () async {
    pending.add(_request('already-delivered'));
    final first = host.acquire();
    final received = listen(first);
    await first.initialize();
    await _turn();
    expect(received.single.recovered, isFalse);
    await subscriptions.last.cancel();
    pending.add(_request('not-yet-delivered'));
    await wake();
    await first.dispose();
    final second = host.acquire();
    final replacement = listen(second);
    await second.initialize();
    expect(replacement.map((request) => request.id), [
      'already-delivered',
      'not-yet-delivered',
    ]);
    expect(replacement.map((request) => request.recovered), [true, false]);
    expect(calls.where((call) => call.method == 'acknowledgeRequest'), isEmpty);
    await expectLater(first.acknowledge('already-delivered'), throwsStateError);
    await expectLater(first.initialize(), throwsStateError);
  });

  test('lease disposal waits for the actual acknowledgement before another generation can borrow', () async {
    pending.add(_request('draining-ack'));
    final first = host.acquire();
    listen(first);
    await first.initialize();
    await _turn();
    acknowledgeGate = Completer<void>();
    acknowledgeReached = Completer<void>();
    final receipt = first.acknowledge('draining-ack');
    await acknowledgeReached!.future;
    var disposed = false;
    final disposing = first.dispose().then((_) => disposed = true);
    await _turn();
    expect(disposed, isFalse);
    expect(host.acquire, throwsStateError);
    acknowledgeGate!.complete();
    await receipt;
    await disposing;
    expect(pending, isEmpty);
    final second = host.acquire();
    final replacement = listen(second);
    await second.initialize();
    expect(replacement, isEmpty);
  });

  test(
    'process close drains a native picker and permanently closes admission',
    () async {
      final first = host.acquire();
      listen(first);
      await first.initialize();
      pickerGate = Completer<void>();
      pickerReached = Completer<void>();
      final picking = first.pickAudioFiles();
      await pickerReached!.future;
      var closed = false;
      final closing = host.close().then((_) => closed = true);
      await _turn();
      expect(closed, isFalse);
      expect(host.acquire, throwsStateError);
      pickerGate!.complete();
      expect(await picking, isFalse);
      await closing;
      expect(host.acquire, throwsStateError);
      await expectLater(first.refresh(), throwsStateError);
      await host.close();
    },
  );

  test('native close failure retains the owner and retries only unconfirmed disposal', () async {
    final connection = _ReentrantConnection()..failingDisposals = 1;
    final processInbox = AndroidAudioInboxHost(connection: connection);
    addTearDown(processInbox.close);
    final cancelReentries = <Future<void>>[];
    final disposeReentries = <Future<void>>[];
    connection.onCancel = () => cancelReentries.add(processInbox.close());
    connection.onDispose = () => disposeReentries.add(processInbox.close());

    final first = processInbox.close();
    expect(processInbox.close(), same(first));
    expect(processInbox.acquire, throwsStateError);
    await expectLater(first, throwsStateError);
    expect(connection.cancellations, 1);
    expect(connection.disposals, 1);
    expect(cancelReentries.single, same(first));
    expect(disposeReentries.single, same(first));

    final retry = processInbox.close();
    expect(retry, isNot(same(first)));
    expect(processInbox.close(), same(retry));
    await retry;
    expect(connection.cancellations, 1);
    expect(connection.disposals, 2);
    expect(disposeReentries.last, same(retry));
    expect(processInbox.close(), same(retry));
    expect(processInbox.acquire, throwsStateError);
  });

  test(
    'synchronous picker retirement shares one lease drain and final host close',
    () async {
      final connection = _ReentrantConnection();
      final processInbox = AndroidAudioInboxHost(connection: connection);
      addTearDown(processInbox.close);
      final lease = processInbox.acquire();
      final pickerGate = Completer<bool>();
      Future<void>? retirement;
      Future<void>? retirementFromDone;
      final subscription = lease.requests.listen(
        (_) {},
        onDone: () => retirementFromDone = lease.dispose(),
      );
      addTearDown(subscription.cancel);
      await lease.initialize();
      connection.onPick = () {
        retirement = lease.dispose();
        return pickerGate.future;
      };

      final picking = lease.pickAudioFiles();
      expect(lease.dispose(), same(retirement));
      expect(processInbox.acquire, throwsStateError);
      var closed = false;
      final closing = processInbox.close().then((_) => closed = true);
      await _turn();
      expect(closed, isFalse);
      expect(connection.disposals, 0);
      pickerGate.complete(false);
      expect(await picking, isFalse);
      await retirement;
      await closing;
      expect(retirementFromDone, same(retirement));
      expect(connection.cancellations, 1);
      expect(connection.disposals, 1);
      expect(processInbox.acquire, throwsStateError);
    },
  );
}
