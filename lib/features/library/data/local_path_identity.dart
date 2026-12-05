import 'dart:io';

import 'package:path/path.dart' as p;

/// Matches local path identity to the host filesystem's case rules.
abstract final class LocalPathIdentity {
  static String normalize(String path, {bool? windows}) {
    // Android provider IDs are opaque, case-sensitive URIs, never file paths.
    if (path.startsWith('content://')) return path;
    final useWindows = windows ?? Platform.isWindows;
    final context = p.Context(
      style: useWindows ? p.Style.windows : p.Style.posix,
    );
    final normalized = context.normalize(path);
    return useWindows ? normalized.toLowerCase() : normalized;
  }

  static bool samePath(String first, String second) =>
      normalize(first) == normalize(second);
}
