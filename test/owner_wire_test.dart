import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';

final class _Transport implements OwnerTransport {
  _Transport(OwnerDispatch dispatch) {
    server = OwnerWireServer(
      bootId: 'boot-1',
      dispatch: dispatch,
      sendEvent: (_, frame) => eventController.add(frame),
    );
  }
  late OwnerWireServer server;
  final eventController = StreamController<String>.broadcast(sync: true);
  final disconnectController = StreamController<void>.broadcast(sync: true);
  int attachments = 0;
  bool loseResult = false;
  int maximumFrame = 0;
  @override
  Stream<String> get events => eventController.stream;
  @override
  Stream<void> get disconnects => disconnectController.stream;
  @override
  Future<OwnerHandshake> attach() async {
    attachments++;
    return const OwnerHandshake(
      bootId: 'boot-1',
      connectionId: 'lease-1',
      filesPath: '/files',
      cachePath: '/cache',
    );
  }

  @override
  Future<String> exchange(String frame) async {
    maximumFrame = maximumFrame < utf8.encode(frame).length
        ? utf8.encode(frame).length
        : maximumFrame;
    final result = await server.exchange('lease-1', frame);
    if (loseResult && OwnerWire.decodeFrame(result)['kind'] == 'result') {
      loseResult = false;
      throw PlatformException(code: 'lost');
    }
    return result;
  }

  @override
  Future<void> detach() => server.detach('lease-1');
  Future<void> close() async {
    await server.close();
    await eventController.close();
    await disconnectController.close();
  }
}

void main() {
  test('large Unicode request and response cross bounded frames without truncation', () async {
    final text = List.filled(100000, '夜航🎵').join();
    final transport = _Transport(
      (operation, payload, context) async => {'text': payload['text']},
    );
    final client = OwnerClient(transport: transport);
    addTearDown(() async {
      await client.close();
      await transport.close();
    });
    expect((await client.call('echo', {'text': text}))['text'], text);
    expect(transport.maximumFrame, lessThan(OwnerWire.maximumFrameBytes));
    expect(transport.attachments, 1);
  });

  test('directives finish before dependent calls while logout bypasses pending AppID save', () async {
    final saving = Completer<void>();
    final entered = Completer<void>();
    final order = <String>[];
    final transport = _Transport((operation, payload, context) async {
      order.add(operation);
      if (operation == 'account.setAppId') {
        entered.complete();
        await saving.future;
      }
      return {};
    });
    final client = OwnerClient(transport: transport);
    addTearDown(() async {
      await client.close();
      await transport.close();
    });
    client.directive('account.setAppId', {'value': '123'});
    await entered.future;
    final dependent = client.call('gateway.resolve', {});
    await client.call('account.disconnect', {});
    expect(order, ['account.setAppId', 'account.disconnect']);
    saving.complete();
    await dependent;
    expect(order, [
      'account.setAppId',
      'account.disconnect',
      'gateway.resolve',
    ]);
  });

  test('long query does not serialize a later authority change', () async {
    final gate = Completer<void>();
    final entered = Completer<void>();
    final transport = _Transport((operation, payload, context) async {
      if (operation == 'scan') {
        entered.complete();
        await gate.future;
      }
      return {'operation': operation};
    });
    final client = OwnerClient(transport: transport);
    addTearDown(() async {
      await client.close();
      await transport.close();
    });
    final scan = client.call('scan', {});
    await entered.future;
    expect(
      (await client.call('account.disconnect', {}))['operation'],
      'account.disconnect',
    );
    gate.complete();
    await scan;
  });

  test('lost mutation result never replays execution', () async {
    var executions = 0;
    final transport = _Transport((operation, payload, context) async {
      executions++;
      return {};
    })..loseResult = true;
    final client = OwnerClient(transport: transport);
    addTearDown(() async {
      await client.close();
      await transport.close();
    });
    await expectLater(
      client.call('mutate', {}),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(executions, 1);
  });

  test(
    'duplicate request shares execution and mismatched bytes are rejected',
    () async {
      var executions = 0;
      final server = OwnerWireServer(
        bootId: 'boot',
        dispatch: (operation, payload, context) async {
          executions++;
          return {'saved': true};
        },
        sendEvent: (_, _) {},
      );
      addTearDown(server.close);
      String request(String operation) => OwnerWire.frame(
        bootId: 'boot',
        connectionId: 'lease',
        requestId: 1,
        kind: 'request',
        data: OwnerWire.message({'operation': operation, 'payload': {}}),
      );
      final first = await server.exchange('lease', request('write'));
      expect(await server.exchange('lease', request('write')), first);
      expect(executions, 1);
      await expectLater(
        server.exchange('lease', request('other')),
        throwsA(isA<OwnerProtocolException>()),
      );
      await server.exchange(
        'lease',
        OwnerWire.frame(
          bootId: 'boot',
          connectionId: 'lease',
          requestId: 1,
          kind: 'release',
        ),
      );
      await expectLater(
        server.exchange('lease', request('write')),
        throwsA(isA<OwnerProtocolException>()),
      );
      expect(executions, 1);
    },
  );

  test('frame identity, version, unknown keys and byte bounds fail before execution', () async {
    var executions = 0;
    final server = OwnerWireServer(
      bootId: 'boot',
      dispatch: (operation, payload, context) async {
        executions++;
        return {};
      },
      sendEvent: (_, _) {},
    );
    addTearDown(server.close);
    final valid = OwnerWire.frame(
      bootId: 'boot',
      connectionId: 'lease',
      requestId: 1,
      kind: 'request',
      data: OwnerWire.message({'operation': 'write', 'payload': {}}),
    );
    final map = jsonDecode(valid) as Map<String, dynamic>;
    for (final malformed in [
      {...map, 'v': 2},
      {...map, 'v': 1.0},
      {...map, 'extra': true},
      {...map, 'bootId': 'old'},
      {...map, 'connectionId': 'other'},
      {...map, 'count': 0},
      {...map, 'data': '!'},
      {...map, 'requestId': 1.5},
    ]) {
      await expectLater(
        server.exchange('lease', jsonEncode(malformed)),
        throwsA(isA<OwnerProtocolException>()),
      );
    }
    expect(
      () => OwnerWire.decodeFrame('夜' * OwnerWire.maximumFrameBytes),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () =>
          OwnerWire.message({'oversized': 'x' * OwnerWire.maximumMessageBytes}),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(executions, 0);
  });

  test(
    'progress is tied to request and cancellation reaches the running query',
    () async {
      final progress = <Map<String, Object?>>[];
      var cancelled = false;
      final transport = _Transport((operation, payload, context) async {
        context.progress({'completed': 1});
        while (!context.isCancelled()) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        return {};
      });
      final client = OwnerClient(transport: transport);
      addTearDown(() async {
        await client.close();
        await transport.close();
      });
      final call = client.call(
        'query',
        {},
        onProgress: (value) {
          progress.add(value);
          cancelled = true;
        },
        isCancelled: () => cancelled,
      );
      await expectLater(call, throwsA(anything));
      expect(progress, [
        {'completed': 1},
      ]);
    },
  );

  test(
    'detach waits accepted work instead of cancelling its mutation',
    () async {
      final gate = Completer<void>();
      final entered = Completer<void>();
      var committed = false;
      final server = OwnerWireServer(
        bootId: 'boot',
        dispatch: (operation, payload, context) async {
          entered.complete();
          await gate.future;
          committed = true;
          return {};
        },
        sendEvent: (_, _) {},
      );
      final request = server.exchange(
        'lease',
        OwnerWire.frame(
          bootId: 'boot',
          connectionId: 'lease',
          requestId: 1,
          kind: 'request',
          data: OwnerWire.message({'operation': 'write', 'payload': {}}),
        ),
      );
      await entered.future;
      var detached = false;
      final detach = server.detach('lease').then((_) => detached = true);
      await Future<void>.delayed(Duration.zero);
      expect(detached, isFalse);
      gate.complete();
      await request;
      await detach;
      expect(committed, isTrue);
      await server.close();
    },
  );

  test(
    'cancel directive and logout retain authority slots under query saturation',
    () async {
      final gate = Completer<void>();
      final operations = <String>[];
      final cancelled = Completer<void>();
      final transport = _Transport((operation, payload, context) async {
        operations.add(operation);
        if (operation == 'query') await gate.future;
        if (operation == 'account.cancelAuthorizing') cancelled.complete();
        return {};
      });
      final client = OwnerClient(transport: transport);
      addTearDown(() async {
        await client.close();
        await transport.close();
      });
      final queries = List.generate(30, (_) => client.call('query', {}));
      while (operations.length < 30) {
        await Future<void>.delayed(Duration.zero);
      }
      await expectLater(
        client.call('query', {}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      client.directive('account.cancelAuthorizing', {});
      await cancelled.future;
      await client.call('account.disconnect', {});
      expect(
        operations
            .where((operation) => operation == 'account.disconnect')
            .length,
        1,
      );
      gate.complete();
      await Future.wait(queries);
    },
  );

  test('cancel directive bypasses a hung persistence directive', () async {
    final saving = Completer<void>();
    final entered = Completer<void>();
    final cancelled = Completer<void>();
    final transport = _Transport((operation, payload, context) async {
      if (operation == 'account.setAppId') {
        entered.complete();
        await saving.future;
      }
      if (operation == 'account.cancelAuthorizing') cancelled.complete();
      return {};
    });
    final client = OwnerClient(transport: transport);
    addTearDown(() async {
      await client.close();
      await transport.close();
    });
    client.directive('account.setAppId', {'value': '123'});
    await entered.future;
    client.directive('account.cancelAuthorizing', {});
    await cancelled.future;
    saving.complete();
  });
}
