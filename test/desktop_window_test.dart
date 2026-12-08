import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/platform/desktop_window.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/tuneberth/desktop_window');
  const codec = StandardMethodCodec();
  late DesktopWindow window;
  late List<MethodCall> calls;

  Future<Object?> fromNative(String method) async {
    final response = Completer<ByteData?>();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(method)),
      response.complete,
    );
    final bytes = await response.future;
    return bytes == null ? null : codec.decodeEnvelope(bytes);
  }

  setUp(() {
    calls = [];
    window = DesktopWindow(channel: channel);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return null;
    });
  });

  tearDown(() {
    channel.setMethodCallHandler(null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'instance directory is created before native privacy enforcement',
    () async {
      final parent = await Directory.systemTemp.createTemp('tuneberth-window-');
      try {
        final directory = Directory('${parent.path}/desktop_instance');
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          expect(await directory.exists(), isTrue);
          calls.add(call);
          return null;
        });
        await window.prepareInstanceDirectory(directory);
        expect(calls.single.method, 'prepareInstanceDirectory');
        expect(calls.single.arguments, directory.path);
      } finally {
        await parent.delete(recursive: true);
      }
    },
  );

  test('privacy enforcement failure is never silently accepted', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth-private-',
    );
    try {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async =>
            throw PlatformException(code: 'private_directory_failed'),
      );
      await expectLater(
        window.prepareInstanceDirectory(directory),
        throwsA(isA<PlatformException>()),
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test('activation and foreground permission use the native bridge', () async {
    await window.allowForeground(12345);
    await window.activate();
    expect(calls.map((call) => call.method), ['allowForeground', 'activate']);
    expect(calls.first.arguments, 12345);
  });

  test('hiding and explicit close use distinct native requests', () async {
    await window.hide();
    await window.requestClose();
    expect(calls.map((call) => call.method), ['hide', 'requestClose']);
  });

  test('hide acknowledgements can repeat before one terminal exit', () async {
    var requests = 0;
    window.setWindowCloseHandler(() async {
      requests++;
      return requests < 3 ? DesktopCloseAction.hide : DesktopCloseAction.exit;
    });
    expect(await fromNative('requestClose'), 'hide');
    expect(await fromNative('requestClose'), 'hide');
    expect(await fromNative('requestClose'), 'exit');
    expect(await fromNative('requestClose'), 'exit');
    expect(requests, 3);
  });

  test(
    'concurrent hides share a decision without making it terminal',
    () async {
      final ready = Completer<DesktopCloseAction>();
      var requests = 0;
      window.setWindowCloseHandler(() {
        requests++;
        return ready.future;
      });
      final first = fromNative('requestClose');
      final second = fromNative('requestClose');
      await Future<void>.delayed(Duration.zero);
      expect(requests, 1);
      ready.complete(DesktopCloseAction.hide);
      expect(await first, 'hide');
      expect(await second, 'hide');
      expect(await fromNative('requestClose'), 'hide');
      expect(requests, 2);
    },
  );

  test(
    'startup failure can display a safe message before the first frame',
    () async {
      await window.showStartupError('听泊初始化失败，请重新启动。');
      expect(calls.single.method, 'showStartupError');
      expect(calls.single.arguments, '听泊初始化失败，请重新启动。');
    },
  );

  test('concurrent native close calls wait for one actual disposal', () async {
    final released = Completer<void>();
    var disposals = 0;
    window.setCloseHandler(() {
      disposals++;
      return released.future;
    });
    var replies = 0;
    final first = fromNative('requestClose').then((_) => replies++);
    final second = fromNative('requestClose').then((_) => replies++);
    await Future<void>.delayed(Duration.zero);
    expect(disposals, 1);
    expect(replies, 0);
    released.complete();
    await Future.wait([first, second]);
    expect(replies, 2);
    expect(disposals, 1);
  });

  test('native close observes an actual disposal failure', () async {
    window.setCloseHandler(
      () => Future<void>.error(StateError('simulated disposal failure')),
    );
    await expectLater(
      fromNative('requestClose'),
      throwsA(isA<PlatformException>()),
    );
  });

  test(
    'failed native close can retry the same handler and then stay closed',
    () async {
      var attempts = 0;
      window.setCloseHandler(() async {
        attempts++;
        if (attempts == 1) throw StateError('simulated disposal failure');
      });

      await expectLater(
        fromNative('requestClose'),
        throwsA(isA<PlatformException>()),
      );
      await fromNative('requestClose');
      await fromNative('requestClose');

      expect(attempts, 2);
    },
  );
}
