import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';

String _reply(Map<String, Object?> request, {String kind = 'ack'}) =>
    OwnerWire.frame(
      bootId: request['bootId']! as String,
      connectionId: request['connectionId']! as String,
      requestId: request['requestId']! as int,
      kind: kind,
      data: kind == 'result'
          ? OwnerWire.message({
              'ok': true,
              'value': {'connectionId': request['connectionId']},
            })
          : const [],
    );

final class _Transport implements OwnerTransport {
  final eventController = StreamController<String>.broadcast(sync: true);
  final disconnectController = StreamController<void>.broadcast(sync: true);
  final held = Completer<String>();
  final entered = Completer<void>();
  int attachments = 0;
  int detachments = 0;

  @override
  Stream<String> get events => eventController.stream;
  @override
  Stream<void> get disconnects => disconnectController.stream;
  @override
  Future<OwnerHandshake> attach() async => OwnerHandshake(
    bootId: 'boot',
    connectionId: 'lease-${++attachments}',
    filesPath: '/files',
    cachePath: '/cache',
  );

  @override
  Future<String> exchange(String raw) async {
    final frame = OwnerWire.decodeFrame(raw);
    if (frame['kind'] != 'request') return _reply(frame);
    final request = OwnerWire.object(
      OwnerWire.readMessage(OwnerWire.data(frame)),
    );
    if (request['operation'] == 'held') {
      entered.complete();
      return held.future;
    }
    return _reply(frame, kind: 'result');
  }

  @override
  Future<void> detach() async => detachments++;

  Future<void> close() async {
    await eventController.close();
    await disconnectController.close();
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tuneberth/owner');
  final messenger = binding.defaultBinaryMessenger;

  test(
    'close joins a lost lease detach until its native acknowledgement',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var detachments = 0;
      var nativeConnection = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'attach':
            return jsonEncode({
              'v': 1,
              'bootId': 'boot',
              'connectionId': 'lease',
              'filesPath': '/files',
              'cachePath': '/cache',
            });
          case 'exchange':
            throw PlatformException(code: 'owner_unavailable');
          case 'detach':
            detachments++;
            if (!nativeConnection) {
              throw PlatformException(code: 'invalid_arguments');
            }
            nativeConnection = false;
            entered.complete();
            await release.future;
            return null;
        }
        throw MissingPluginException();
      });
      final transport = MethodChannelOwnerTransport();
      final client = OwnerClient(transport: transport);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await client.close().catchError((Object _) {});
        await transport.close().catchError((Object _) {});
        messenger.setMockMethodCallHandler(channel, null);
      });

      await expectLater(
        client.call('lost', {}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await entered.future;
      var closed = false;
      final closing = client.close();
      expect(client.close(), same(closing));
      final expectation = expectLater(
        closing.then((_) => closed = true),
        completes,
      );
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await expectation;
      expect(detachments, 1);
    },
  );

  test(
    'transport shares detach and waits for it before attaching a new lease',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var attachments = 0;
      var detachments = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'attach') {
          return jsonEncode({
            'v': 1,
            'bootId': 'boot',
            'connectionId': 'lease-${++attachments}',
            'filesPath': '/files',
            'cachePath': '/cache',
          });
        }
        if (call.method == 'detach') {
          detachments++;
          if (call.arguments == 'lease-1') {
            entered.complete();
            await release.future;
          }
          return null;
        }
        throw MissingPluginException();
      });
      final transport = MethodChannelOwnerTransport();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await transport.close();
        messenger.setMockMethodCallHandler(channel, null);
      });

      expect((await transport.attach()).connectionId, 'lease-1');
      final detaching = transport.detach();
      await entered.future;
      expect(transport.detach(), same(detaching));
      final attaching = transport.attach();
      await Future<void>.delayed(Duration.zero);
      expect(attachments, 1);
      release.complete();
      await detaching;
      expect((await attaching).connectionId, 'lease-2');
      expect(detachments, 1);
      expect(attachments, 2);
    },
  );

  test(
    'failed native detach still closes client and transport event streams',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'attach') {
          return jsonEncode({
            'v': 1,
            'bootId': 'boot',
            'connectionId': 'lease',
            'filesPath': '/files',
            'cachePath': '/cache',
          });
        }
        throw PlatformException(code: 'owner_unavailable');
      });
      final transport = MethodChannelOwnerTransport();
      final client = OwnerClient(transport: transport);
      final clientDone = Completer<void>();
      final eventsDone = Completer<void>();
      final disconnectsDone = Completer<void>();
      final subscriptions = <StreamSubscription<Object?>>[
        client.events.listen((_) {}, onDone: clientDone.complete),
        transport.events.listen((_) {}, onDone: eventsDone.complete),
        transport.disconnects.listen((_) {}, onDone: disconnectsDone.complete),
      ];
      addTearDown(() async {
        await client.close().catchError((Object _) {});
        await transport.close().catchError((Object _) {});
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
        messenger.setMockMethodCallHandler(channel, null);
      });

      await client.initialize();
      await expectLater(client.close(), throwsA(isA<PlatformException>()));
      await Future.wait([
        clientDone.future,
        eventsDone.future,
        disconnectsDone.future,
      ]);
      await expectLater(
        transport.attach(),
        throwsA(isA<OwnerUnavailableException>()),
      );
    },
  );

  for (final error in <Object>[
    PlatformException(code: 'old-lease-unavailable'),
    MissingPluginException('old messenger retired'),
    const OwnerProtocolException(),
  ]) {
    test(
      'late ${error.runtimeType} from an old lease preserves the new lease',
      () async {
        final transport = _Transport();
        final client = OwnerClient(transport: transport);
        final events = <String>[];
        final subscription = client.events.listen(
          (event) => events.add(event.kind),
        );
        addTearDown(() async {
          if (!transport.held.isCompleted) {
            transport.held.completeError(const OwnerUnavailableException());
          }
          await client.close();
          await subscription.cancel();
          await transport.close();
        });

        final old = client.call('held', {});
        final oldExpectation = expectLater(old, throwsA(anything));
        await transport.entered.future;
        transport.disconnectController.add(null);
        expect((await client.call('fresh', {}))['connectionId'], 'lease-2');
        expect(transport.attachments, 2);
        expect(transport.detachments, 1);

        transport.held.completeError(error);
        await oldExpectation;
        expect(
          (await client.call('still-fresh', {}))['connectionId'],
          'lease-2',
        );
        expect(transport.attachments, 2);
        expect(transport.detachments, 1);
        expect(events.where((kind) => kind == 'disconnected').length, 1);
      },
    );
  }
}
