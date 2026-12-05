import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/platform/desktop_instance.dart';

void main() {
  late Directory directory;
  final children = <_Child>[];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-instance-');
  });

  tearDown(() async {
    for (final child in children.reversed) {
      await child.stop();
    }
    children.clear();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  Future<_Child> spawn([
    String mode = 'owner',
    List<String> paths = const [],
  ]) async {
    final child = await _Child.start(directory, mode, paths);
    children.add(child);
    return child;
  }

  test(
    'second process forwards Unicode paths; it cannot become an owner',
    () async {
      final first = await spawn();
      expect((await first.next())['event'], 'owner');
      first.send('attach');
      expect((await first.next())['event'], 'attached');
      final paths = [p.join(directory.path, '音乐 #1.flac')];
      final second = await spawn('forward', paths);
      expect(await first.next(), {'event': 'request', 'paths': paths});
      expect((await first.next())['event'], 'handled');
      expect((await second.next())['event'], 'forwarded');
      expect(await second.process.exitCode, 0);
    },
  );

  test(
    'a launch without files activates through the same owned inbox',
    () async {
      final first = await spawn();
      await first.next();
      first.send('attach');
      await first.next();
      final second = await spawn('forward');
      expect(await first.next(), {'event': 'request', 'paths': []});
      await first.next();
      expect((await second.next())['event'], 'forwarded');
    },
  );

  test(
    'startup request is not acknowledged before dependencies attach',
    () async {
      final first = await spawn();
      await first.next();
      final second = await spawn('forward', [
        p.join(directory.path, 'start.flac'),
      ]);
      final completion = second.next();
      var acknowledged = false;
      unawaited(completion.then((_) => acknowledged = true));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(acknowledged, isFalse);
      first.send('attach');
      expect((await first.next())['event'], 'attached');
      await first.next();
      await first.next();
      expect((await completion)['event'], 'forwarded');
    },
  );

  test(
    'close drains an accepted operation before releasing the OS lock',
    () async {
      final first = await spawn();
      await first.next();
      first.send('attach-slow');
      await first.next();
      final second = await spawn('forward', [
        p.join(directory.path, 'slow.flac'),
      ]);
      expect((await first.next())['event'], 'request');
      first.send('close');
      expect((await first.next())['event'], 'handled');
      expect((await second.next())['event'], 'forwarded');
      expect((await first.next())['event'], 'closed');
      expect(await first.process.exitCode, 0);
      expect(
        await File(p.join(directory.path, DesktopInstance.metadataName))
            .exists(),
        isFalse,
      );
      expect(
        await File(p.join(directory.path, DesktopInstance.lockName)).exists(),
        isTrue,
      );
      final replacement = await spawn();
      expect((await replacement.next())['event'], 'owner');
    },
  );

  test(
    'a killed owner leaves metadata but cannot retain the process lock',
    () async {
      final first = await spawn();
      await first.next();
      final previous = await _endpoint(directory);
      await first.stop();
      expect(
        await File(p.join(directory.path, DesktopInstance.metadataName))
            .exists(),
        isTrue,
      );
      final replacement = await spawn();
      expect((await replacement.next())['event'], 'owner');
      expect((await _endpoint(directory))['token'], isNot(previous['token']));
    },
  );

  test(
    'drained owner retains the lock throughout native player teardown',
    () async {
      final first = await spawn();
      await first.next();
      first.send('attach');
      await first.next();
      first.send('drain');
      expect((await first.next())['event'], 'drained');
      expect(
        await File(p.join(directory.path, DesktopInstance.metadataName))
            .exists(),
        isFalse,
      );
      final second = await spawn('forward');
      expect(await second.next(), {
        'event': 'error',
        'type': 'DesktopInstanceException',
        'message': '另一个听泊窗口正在启动或退出，暂时无法转交文件。请检查原窗口后重试。',
      });
      expect(await second.process.exitCode, 0);
      first.send('close');
      expect((await first.next())['event'], 'closed');
      expect(await first.process.exitCode, 0);
      final replacement = await spawn();
      expect((await replacement.next())['event'], 'owner');
    },
  );

  test(
    'a live lock with missing metadata never starts a second player',
    () async {
      final first = await spawn();
      await first.next();
      await File(p.join(directory.path, DesktopInstance.metadataName)).delete();
      final second = await spawn('forward');
      expect(await second.next(), {
        'event': 'error',
        'type': 'DesktopInstanceException',
        'message': '另一个听泊窗口正在启动或退出，暂时无法转交文件。请检查原窗口后重试。',
      });
      expect(await second.process.exitCode, 0);
    },
  );

  test(
    'malformed stale metadata is replaced only after acquiring the lock',
    () async {
      await File(p.join(directory.path, DesktopInstance.metadataName))
          .writeAsString('not-json');
      final first = await spawn();
      expect((await first.next())['event'], 'owner');
      expect((await _endpoint(directory))['version'], 1);
    },
  );

  test(
    'request identity deduplicates processing and rejects changed payload',
    () async {
      final owner = await DesktopInstance.start(
        directory: directory,
        paths: [],
      );
      var count = 0;
      owner!.attach((_) async => count++);
      try {
        final endpoint = await _endpoint(directory);
        final id = 'a' * 32;
        final path = p.join(directory.path, 'same.flac');
        expect(
          await _post(endpoint, {
            'version': 1,
            'id': id,
            'paths': [path],
          }),
          200,
        );
        expect(
          await _post(endpoint, {
            'version': 1,
            'id': id,
            'paths': [path],
          }),
          200,
        );
        expect(count, 1);
        expect(
          await _post(endpoint, {'version': 1, 'id': id, 'paths': []}),
          400,
        );
        expect(count, 1);
      } finally {
        await owner.close();
      }
    },
  );

  test(
    'unauthenticated and browser-origin requests cannot open audio',
    () async {
      final owner = await DesktopInstance.start(
        directory: directory,
        paths: [],
      );
      var count = 0;
      owner!.attach((_) async => count++);
      try {
        final endpoint = await _endpoint(directory);
        final body = {'version': 1, 'id': 'b' * 32, 'paths': []};
        expect(await _post(endpoint, body, token: 'wrong'), 403);
        expect(
          await _post(endpoint, body, origin: 'http://example.invalid'),
          403,
        );
        expect(count, 0);
      } finally {
        await owner.close();
      }
    },
  );

  test(
    'invalid relative, control and oversized path requests are rejected',
    () async {
      final owner = await DesktopInstance.start(
        directory: directory,
        paths: [],
      );
      owner!.attach((_) async => fail('must not dispatch invalid input'));
      try {
        final endpoint = await _endpoint(directory);
        for (final paths in [
          ['relative.flac'],
          [p.join(directory.path, 'bad\u0000.flac')],
          List.filled(257, p.join(directory.path, 'song.flac')),
          [p.join(directory.path, '${'x' * 16385}.flac')],
        ]) {
          expect(
            await _post(endpoint, {
              'version': 1,
              'id': 'c' * 32,
              'paths': paths,
            }),
            400,
          );
        }
      } finally {
        await owner.close();
      }
    },
  );

  test(
    'failed operation returns failure and does not block the next request',
    () async {
      final owner = await DesktopInstance.start(
        directory: directory,
        paths: [],
      );
      var count = 0;
      owner!.attach((_) async {
        if (count++ == 0) throw StateError('simulated');
      });
      try {
        final endpoint = await _endpoint(directory);
        expect(
          await _post(endpoint, {'version': 1, 'id': 'd' * 32, 'paths': []}),
          500,
        );
        expect(
          await _post(endpoint, {'version': 1, 'id': 'e' * 32, 'paths': []}),
          200,
        );
        expect(count, 2);
      } finally {
        await owner.close();
      }
    },
  );

  test(
    'initialization failure rejects queued request before cleanup',
    () async {
      final owner = await DesktopInstance.start(
        directory: directory,
        paths: [],
      );
      final endpoint = await _endpoint(directory);
      final request = _post(endpoint, {
        'version': 1,
        'id': 'f' * 32,
        'paths': [],
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await owner!.close();
      expect(await request, 500);
      expect(
        await File(p.join(directory.path, DesktopInstance.metadataName))
            .exists(),
        isFalse,
      );
    },
  );

  test(
    'closing owner cannot delete metadata for a different identity',
    () async {
      final owner = await DesktopInstance.start(
        directory: directory,
        paths: [],
      );
      final endpoint = await _endpoint(directory);
      endpoint['token'] = '1' * 64;
      final file = File(p.join(directory.path, DesktopInstance.metadataName));
      await file.writeAsString(jsonEncode(endpoint));
      await owner!.close();
      expect(await file.exists(), isTrue);
      expect((await _endpoint(directory))['token'], '1' * 64);
    },
  );
}

Future<Map<String, dynamic>> _endpoint(Directory directory) async =>
    (jsonDecode(
      await File(p.join(directory.path, DesktopInstance.metadataName))
          .readAsString(),
    ) as Map).cast<String, dynamic>();

Future<int> _post(
  Map<String, dynamic> endpoint,
  Map<String, Object> body, {
  String? token,
  String? origin,
}) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final request = await client.postUrl(
      Uri.http('127.0.0.1:${endpoint['port']}', '/v1/open'),
    );
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${token ?? endpoint['token']}',
    );
    if (origin != null) request.headers.set('origin', origin);
    request.write(jsonEncode(body));
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  } finally {
    client.close(force: true);
  }
}

final class _Child {
  _Child(this.process, this._lines, this._errors);
  final Process process;
  final StreamIterator<String> _lines;
  final Future<String> _errors;
  var stopped = false;

  static Future<_Child> start(
    Directory directory,
    String mode,
    List<String> paths,
  ) async {
    final process = await Process.start(_dartExecutable(), [
      // Direct VM execution avoids dartdev's package build hooks and its
      // telemetry helper processes; this helper imports only pure Dart.
      '--disable-dart-dev',
      '--packages=${p.absolute('.dart_tool/package_config.json')}',
      p.absolute('test/support/desktop_instance_process.dart'),
      directory.path,
      mode,
      jsonEncode(paths),
    ]);
    return _Child(
      process,
      StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ),
      process.stderr.transform(utf8.decoder).join(),
    );
  }

  Future<Map<String, dynamic>> next() async {
    if (!await _lines.moveNext().timeout(const Duration(seconds: 10))) {
      throw StateError('Child exited without an event: ${await _errors}');
    }
    return (jsonDecode(_lines.current) as Map).cast<String, dynamic>();
  }

  void send(String command) => process.stdin.writeln(command);

  Future<void> stop() async {
    if (stopped) return;
    stopped = true;
    process.kill();
    try {
      await process.stdin.close();
    } on IOException {
      // The killed helper can close its input pipe before our handle flushes.
    }
    await process.exitCode.timeout(const Duration(seconds: 5));
    await _lines.cancel();
    await _errors;
  }
}

String _dartExecutable() {
  var directory = File(Platform.resolvedExecutable).parent;
  final name = Platform.isWindows ? 'dart.exe' : 'dart';
  if (p.basename(Platform.resolvedExecutable).toLowerCase() == name) {
    return Platform.resolvedExecutable;
  }
  for (var depth = 0; depth < 7; depth++) {
    final candidate = File(p.join(directory.path, 'dart-sdk', 'bin', name));
    if (candidate.existsSync()) return candidate.path;
    directory = directory.parent;
  }
  throw StateError(
    'Could not locate the Dart SDK for cross-process lock tests.',
  );
}
