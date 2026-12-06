import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';

const _channel = MethodChannel('tuneberth/owner');
const _codec = StandardMethodCodec();

Map<String, Object?> _handshake({
  String bootId = 'boot-one',
  String connectionId = 'connection-one',
}) => {
  'v': 1,
  'bootId': bootId,
  'connectionId': connectionId,
  'filesPath': '/private/app/files',
  'cachePath': '/private/app/cache',
};

String _event(String bootId, String connectionId) => OwnerWire.frame(
  bootId: bootId,
  connectionId: connectionId,
  requestId: 0,
  kind: 'event',
  data: OwnerWire.message({
    'kind': 'downloadsChanged',
    'payload': {'revision': 7},
  }),
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) native;
  final transports = <MethodChannelOwnerTransport>[];
  final subscriptions = <StreamSubscription<Object?>>[];

  MethodChannelOwnerTransport createTransport() {
    final transport = MethodChannelOwnerTransport();
    transports.add(transport);
    return transport;
  }

  Future<void> sendNative(String method, Object? arguments) async {
    final received = Completer<void>();
    await messenger.handlePlatformMessage(
      _channel.name,
      _codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) => received.complete(),
    );
    await received.future;
    // Stream controllers are asynchronous; finish delivery before assertions.
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    calls = [];
    native = (call) async {
      if (call.method == 'attach') return jsonEncode(_handshake());
      if (call.method == 'exchange') return 'native-wire-result';
      return null;
    };
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return native(call);
    });
  });

  tearDown(() async {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    subscriptions.clear();
    for (final transport in transports) {
      await transport.close();
    }
    transports.clear();
    messenger.setMockMethodCallHandler(_channel, null);
  });

  test(
    'five-field v1 UI handshake attaches and reuses one native lease',
    () async {
      final transport = createTransport();
      final first = await transport.attach();
      final repeated = await transport.attach();
      expect(identical(first, repeated), isTrue);
      expect(first.bootId, 'boot-one');
      expect(first.connectionId, 'connection-one');
      expect(first.filesPath, '/private/app/files');
      expect(first.cachePath, '/private/app/cache');
      expect(calls.map((call) => call.method), ['attach']);
      expect(calls.single.arguments, isNull);

      const frame = 'serialized-request-preserved-verbatim';
      expect(await transport.exchange(frame), 'native-wire-result');
      expect(calls.last.method, 'exchange');
      expect(calls.last.arguments, frame);
      await transport.detach();
      expect(calls.last.method, 'detach');
      expect(calls.last.arguments, first.connectionId);
      await transport.detach();
      expect(calls.where((call) => call.method == 'detach'), hasLength(1));
    },
  );

  test(
    'concurrent attaches and detach wait for actual native acknowledgements',
    () async {
      final attached = Completer<Object?>();
      final detachEntered = Completer<void>();
      final detached = Completer<Object?>();
      var attachment = 0;
      native = (call) {
        if (call.method == 'attach') {
          attachment++;
          return attachment == 1
              ? attached.future
              : Future.value(
                  jsonEncode(_handshake(connectionId: 'connection-new')),
                );
        }
        if (call.method == 'detach') {
          if (!detachEntered.isCompleted) detachEntered.complete();
          return detached.future;
        }
        return Future.value(null);
      };
      final transport = createTransport();
      final first = transport.attach();
      final repeated = transport.attach();
      final release = transport.detach();
      Future<OwnerHandshake>? replacement;
      try {
        expect(identical(first, repeated), isTrue);
        attached.complete(jsonEncode(_handshake()));
        await detachEntered.future;
        expect(calls.where((call) => call.method == 'attach'), hasLength(1));
        expect(calls.last.arguments, 'connection-one');

        replacement = transport.attach();
        await Future<void>.delayed(Duration.zero);
        expect(attachment, 1);
        detached.complete(null);
        await release;
        expect((await replacement).connectionId, 'connection-new');
        expect(attachment, 2);
      } finally {
        if (!attached.isCompleted) attached.complete(jsonEncode(_handshake()));
        if (!detached.isCompleted) detached.complete(null);
        await first;
        await repeated;
        await release;
        await replacement;
        // Teardown still drains a native lease if an assertion above fails.
        native = (_) async => null;
      }
    },
  );

  final invalidHandshakes = <(String, Object?)>[
    ('null response', null),
    ('unsupported version', jsonEncode({..._handshake(), 'v': 2})),
    ('null version', jsonEncode({..._handshake(), 'v': null})),
    ('missing cache path', jsonEncode(_handshake()..remove('cachePath'))),
    ('empty connection', jsonEncode({..._handshake(), 'connectionId': ''})),
    ('non-string path', jsonEncode({..._handshake(), 'filesPath': 99})),
    (
      'runtime scheduling leaks a sixth field',
      jsonEncode({..._handshake(), 'systemScheduling': true}),
    ),
    ('non-object response', jsonEncode([])),
    ('oversized response', List.filled(16 * 1024 + 1, 'x').join()),
  ];
  for (final (label, response) in invalidHandshakes) {
    test('rejects $label without retaining a connection', () async {
      final transport = createTransport();
      native = (_) async => response;
      await expectLater(
        transport.attach(),
        throwsA(isA<OwnerProtocolException>()),
      );
      await transport.detach();
      expect(calls.where((call) => call.method == 'detach'), isEmpty);

      native = (call) async => call.method == 'attach'
          ? jsonEncode(_handshake(connectionId: 'valid-after-rejection'))
          : null;
      expect((await transport.attach()).connectionId, 'valid-after-rejection');
      expect(calls.where((call) => call.method == 'attach'), hasLength(2));
    });
  }

  test('a null exchange response is a protocol failure', () async {
    final transport = createTransport();
    await transport.attach();
    native = (_) async => null;
    await expectLater(
      transport.exchange('request'),
      throwsA(isA<OwnerProtocolException>()),
    );
  });

  test(
    'events route by both lease identities and detached old frames are ignored',
    () async {
      final handshakes = [
        _handshake(),
        _handshake(bootId: 'boot-two', connectionId: 'connection-two'),
        _handshake(bootId: 'boot-three', connectionId: 'connection-three'),
      ];
      var next = 0;
      native = (call) async =>
          call.method == 'attach' ? jsonEncode(handshakes[next++]) : null;
      final first = createTransport();
      final second = createTransport();
      await first.attach();
      await second.attach();
      final firstEvents = <String>[];
      final secondEvents = <String>[];
      var firstDisconnects = 0;
      var secondDisconnects = 0;
      subscriptions.addAll([
        first.events.listen(firstEvents.add),
        second.events.listen(secondEvents.add),
        first.disconnects.listen((_) => firstDisconnects++),
        second.disconnects.listen((_) => secondDisconnects++),
      ]);
      final original = _event('boot-one', 'connection-one');
      final other = _event('boot-two', 'connection-two');
      await sendNative('event', original);
      await sendNative('event', other);
      await sendNative('event', _event('boot-one', 'connection-two'));
      await sendNative('event', _event('boot-two', 'connection-one'));
      expect(firstEvents, [original]);
      expect(secondEvents, [other]);

      await first.detach();
      await sendNative('event', original);
      await sendNative('closed', 'boot-one');
      expect(firstEvents, [original]);
      expect(firstDisconnects, 0);
      expect((await first.attach()).connectionId, 'connection-three');
      await sendNative('event', original);
      await sendNative('closed', 'boot-one');
      expect(firstDisconnects, 0);
      final current = _event('boot-three', 'connection-three');
      await sendNative('event', current);
      expect(firstEvents, [original, current]);
      await sendNative('closed', 'unrelated-boot');
      expect(secondDisconnects, 0);
      await sendNative('closed', 'boot-three');
      expect(firstDisconnects, 1);
      expect(secondDisconnects, 0);
      await sendNative('event', current);
      expect(firstEvents, [original, current]);
      await sendNative('event', other);
      expect(secondEvents, [other, other]);
    },
  );

  test('closed transport releases once and cannot attach again', () async {
    final transport = createTransport();
    await transport.attach();
    await transport.close();
    await transport.close();
    expect(calls.where((call) => call.method == 'detach'), hasLength(1));
    await expectLater(
      transport.attach(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(calls.where((call) => call.method == 'attach'), hasLength(1));
  });
}
