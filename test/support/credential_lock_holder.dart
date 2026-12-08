import 'dart:convert';
import 'dart:io';

/// A real second process, independent of Flutter and credential test doubles.
Future<void> main(List<String> arguments) async {
  final file = await File(arguments.single).open(mode: FileMode.append);
  try {
    await file.lock(FileLock.exclusive);
    stdout.writeln('locked');
    await stdout.flush();
    await stdin.transform(utf8.decoder).transform(const LineSplitter()).first;
    await file.unlock();
  } finally {
    await file.close();
  }
}
