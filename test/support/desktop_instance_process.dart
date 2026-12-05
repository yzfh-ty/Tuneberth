import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tuneberth/core/platform/desktop_instance.dart';

/// Pure-Dart child process: Flutter tests must exercise OS locks across actual
/// process boundaries because POSIX record locks are not same-process mutexes.
Future<void> main(List<String> arguments) async {
  final directory = Directory(arguments[0]);
  final mode = arguments[1];
  final selected = arguments.length > 2
      ? (jsonDecode(arguments[2]) as List).cast<String>()
      : <String>[];
  DesktopInstance? instance;
  try {
    instance = await DesktopInstance.start(
      directory: directory,
      paths: selected,
      startupTimeout: const Duration(seconds: 2),
      requestTimeout: const Duration(seconds: 4),
    );
    if (instance == null) {
      stdout.writeln(jsonEncode({'event': 'forwarded'}));
      return;
    }
    stdout.writeln(jsonEncode({'event': 'owner', 'pid': pid}));
    if (mode == 'forward') {
      await instance.close();
      return;
    }
    final owner = instance;
    final commands = stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    var attached = false;
    await for (final command in commands) {
      if (command == 'attach' || command == 'attach-slow') {
        if (attached) continue;
        attached = true;
        owner.attach((paths) async {
          stdout.writeln(jsonEncode({'event': 'request', 'paths': paths}));
          if (command == 'attach-slow') {
            await Future<void>.delayed(const Duration(milliseconds: 400));
          }
          stdout.writeln(jsonEncode({'event': 'handled', 'paths': paths}));
        });
        stdout.writeln(jsonEncode({'event': 'attached'}));
      } else if (command == 'drain') {
        await owner.stopAcceptingAndDrain();
        stdout.writeln(jsonEncode({'event': 'drained'}));
      } else if (command == 'close') {
        await owner.close();
        stdout.writeln(jsonEncode({'event': 'closed'}));
        await stdout.flush();
        // stdin's Windows cancellation waits for its outstanding native read;
        // there is intentionally no more interactive work in this helper.
        exit(0);
      }
    }
  } on DesktopInstanceException catch (error) {
    // A rejected launch is an expected protocol outcome, not a harness crash.
    // Keep it distinguishable from unexpected IO/VM failures by its exact type.
    stdout.writeln(
      jsonEncode({
        'event': 'error',
        'type': 'DesktopInstanceException',
        'message': error.message,
      }),
    );
  } catch (error) {
    stdout.writeln(jsonEncode({'event': 'error', 'message': error.toString()}));
    exitCode = 2;
  } finally {
    await instance?.close();
  }
  await stdout.flush();
  await stderr.flush();
  exit(exitCode);
}
