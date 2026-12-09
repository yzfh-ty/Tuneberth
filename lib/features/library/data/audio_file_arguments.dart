import 'dart:io';
import 'dart:convert';

import 'package:path/path.dart' as p;

/// Decodes explicit desktop file arguments without interpreting them as URLs
/// to fetch or importing their parent directories. The importer verifies file
/// type, permissions, supported extensions and managed-storage exclusions.
abstract final class AudioFileArguments {
  /// Drops must identify existing locations explicitly. Unlike command-line
  /// arguments, relative text must never be resolved against the process cwd.
  /// Bounds apply before normalization and deduplication, not just to survivors.
  static List<String> parseDrop(Iterable<String> values, {bool? windows}) {
    final useWindows = windows ?? Platform.isWindows;
    final paths = p.Context(
      style: useWindows ? p.Style.windows : p.Style.posix,
    );
    bool isFullyQualified(String value) =>
        paths.isAbsolute(value) &&
        (!useWindows ||
            RegExp(r'^(?:[a-zA-Z]:[\\/]|[\\/]{2}[^\\/]+[\\/][^\\/]+)')
                .hasMatch(value));
    final selected = <String>[];
    var count = 0;
    var bytes = 0;
    for (final value in values) {
      if (++count > 256 || value.length > 16384) {
        throw const FormatException('Too many or oversized dropped paths');
      }
      bytes += utf8.encode(value).length;
      if (bytes > 256 * 1024) {
        throw const FormatException('Oversized dropped selection');
      }
      if (value.isEmpty || value.contains('\u0000')) continue;
      if (isFullyQualified(value)) {
        selected.add(value);
        continue;
      }
      final uri = Uri.tryParse(value);
      if (uri == null ||
          uri.scheme != 'file' ||
          !uri.hasAbsolutePath ||
          uri.hasQuery ||
          uri.hasFragment ||
          uri.userInfo.isNotEmpty ||
          uri.hasPort ||
          !RegExp(r'^file:/', caseSensitive: false).hasMatch(value)) {
        continue;
      }
      try {
        final decoded = uri.toFilePath(windows: useWindows);
        // A root-relative Windows URI still needs a drive. Reject it before
        // parse() can supply one from the current working directory.
        if (isFullyQualified(decoded)) selected.add(decoded);
      } on UnsupportedError {
        continue;
      } on ArgumentError {
        continue;
      }
    }
    return parse(selected, windows: useWindows);
  }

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
