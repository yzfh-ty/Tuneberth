import 'dart:io';

import 'package:path/path.dart' as p;

/// Decodes explicit desktop file arguments without interpreting them as URLs
/// to fetch or importing their parent directories. The importer verifies file
/// type, permissions, supported extensions and managed-storage exclusions.
abstract final class AudioFileArguments {
  static List<String> parse(
    Iterable<String> arguments, {
    String? workingDirectory,
    bool? windows,
  }) {
    final useWindows = windows ?? Platform.isWindows;
    final paths = p.Context(
      style: useWindows ? p.Style.windows : p.Style.posix,
      current: workingDirectory ?? Directory.current.path,
    );
    final result = <String>[];
    final seen = <String>{};
    var literal = false;
    for (final value in arguments) {
      if (!literal && value == '--') {
        literal = true;
        continue;
      }
      if (value.isEmpty || value.contains('\u0000')) continue;
      if (!literal && value.startsWith('-')) continue;
      String filePath;
      final uri = Uri.tryParse(value);
      if (uri != null &&
          uri.hasScheme &&
          !(useWindows && RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(value))) {
        if (uri.scheme != 'file' ||
            uri.hasQuery ||
            uri.hasFragment ||
            uri.userInfo.isNotEmpty ||
            uri.hasPort) {
          continue;
        }
        try {
          filePath = uri.toFilePath(windows: useWindows);
        } on UnsupportedError {
          continue;
        } on ArgumentError {
          continue;
        }
      } else {
        filePath = value;
      }
      final absolute = paths.normalize(paths.absolute(filePath));
      if (seen.add(useWindows ? absolute.toLowerCase() : absolute)) {
        result.add(absolute);
      }
    }
    return List.unmodifiable(result);
  }
}
