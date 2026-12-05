import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/network/open115_config.dart';
import '../domain/music_track.dart';
import 'local_path_identity.dart';

final class M3uEntry {
  const M3uEntry({required this.location, this.trackId});

  final String location;
  final String? trackId;
}

final class M3uDocument {
  const M3uDocument({required this.name, required this.entries});

  final String name;
  final List<M3uEntry> entries;
}

final class M3uMatchResult {
  const M3uMatchResult({
    required this.trackIds,
    required this.unmatchedCount,
    required this.duplicateCount,
  });

  final List<String> trackIds;
  final int unmatchedCount;
  final int duplicateCount;
}

/// Matches indexed tracks and proposes explicit local files for confirmation.
/// Cloud tracks use stable library identities; signed playback URLs and OAuth
/// credentials never enter exported files.
class M3uPlaylistService {
  M3uPlaylistService({bool? windows}) : windows = windows ?? Platform.isWindows;

  static const maxBytes = 4 * 1024 * 1024;
  static const maxEntries = 50000;
  final bool windows;

  M3uDocument parseBytes(List<int> bytes) {
    if (bytes.length > maxBytes) {
      throw const FormatException('歌单文件不能超过 4 MB');
    }
    final String content;
    try {
      content = utf8.decode(bytes);
    } on FormatException {
      throw const FormatException('请将 M3U 歌单保存为 UTF-8 编码后重试');
    }
    return parse(content);
  }

  M3uDocument parse(String content) {
    if (utf8.encode(content).length > maxBytes) {
      throw const FormatException('歌单文件不能超过 4 MB');
    }
    if (content.contains('\u0000')) throw const FormatException('歌单文件包含无效字符');
    final entries = <M3uEntry>[];
    var name = '';
    String? trackId;
    for (final raw in const LineSplitter().convert(
      content.replaceFirst('\ufeff', ''),
    )) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-')) {
        throw const FormatException('暂不支持 HLS 视频或直播清单，请选择音乐 M3U 歌单');
      }
      if (line.startsWith('#PLAYLIST:')) {
        name = line.substring(10).trim();
      } else if (line.startsWith('#TUNEBERTH-ID:')) {
        try {
          trackId = Uri.decodeComponent(line.substring(14).trim());
        } on FormatException {
          trackId = null;
        }
      } else if (!line.startsWith('#')) {
        entries.add(M3uEntry(location: line, trackId: trackId));
        trackId = null;
        if (entries.length > maxEntries) {
          throw const FormatException('歌单最多支持 50000 个条目');
        }
      }
    }
    return M3uDocument(name: name, entries: List.unmodifiable(entries));
  }

  M3uMatchResult match(
    M3uDocument document,
    List<MusicTrack> library, {
    String? playlistPath,
  }) {
    final byId = {for (final track in library) track.id: track};
    final byPath = {
      for (final track in library)
        if (track.isLocal && track.filePath.isNotEmpty)
          LocalPathIdentity.normalize(track.filePath, windows: windows): track,
    };
    final ids = <String>[];
    final seen = <String>{};
    var unmatched = 0;
    var duplicates = 0;
    for (final entry in document.entries) {
      var track = byId[entry.trackId];
      final uri = Uri.tryParse(entry.location);
      if (track == null &&
          uri != null &&
          uri.scheme == 'tuneberth' &&
          uri.host == 'track' &&
          uri.pathSegments.length == 1) {
        track = byId[uri.pathSegments.single];
      }
      if (track == null) {
        final path = _localPath(entry.location, playlistPath);
        if (path != null) {
          track = byPath[LocalPathIdentity.normalize(path, windows: windows)];
        }
      }
      if (track == null) {
        unmatched++;
      } else if (seen.add(track.id)) {
        ids.add(track.id);
      } else {
        duplicates++;
      }
    }
    return M3uMatchResult(
      trackIds: List.unmodifiable(ids),
      unmatchedCount: unmatched,
      duplicateCount: duplicates,
    );
  }

  /// Unmatched supported files in first-entry order, without reading files or
  /// scanning directories. Callers must confirm/import through the existing
  /// local importer before matching again; candidates are not playable rows.
  List<String> localFilesToImport(
    M3uDocument document,
    List<MusicTrack> library, {
    String? playlistPath,
  }) {
    final indexedIds = {for (final track in library) track.id};
    final indexedPaths = {
      for (final track in library)
        if (track.isLocal && track.filePath.isNotEmpty)
          LocalPathIdentity.normalize(track.filePath, windows: windows),
    };
    // playlistPath is the actual selected filesystem path; '#' and '?' in
    // that filename are not entry URI fragments or query parameters.
    final base =
        playlistPath == null ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(playlistPath)
        ? null
        : _localPath(playlistPath, null);
    final paths = p.Context(style: windows ? p.Style.windows : p.Style.posix);
    final result = <String>[];
    final seen = <String>{};
    for (final entry in document.entries) {
      // Use the same stable-identity priority as match: an existing track ID
      // owns this entry even if its old exported location no longer matches.
      if (indexedIds.contains(entry.trackId)) continue;
      // tuneberth identities (matched or unknown) are never filesystem
      // candidates, so the strict scheme check also skips those entries.
      final path = _strictLocalPath(entry.location, base);
      if (path == null) continue;
      final identity = LocalPathIdentity.normalize(path, windows: windows);
      if (indexedPaths.contains(identity) ||
          !Open115Config.isAudioFileName(paths.basename(path))) {
        continue;
      }
      if (seen.add(identity)) result.add(path);
    }
    return List.unmodifiable(result);
  }

  String? _strictLocalPath(String location, String? playlistPath) {
    if (location.trim().isEmpty ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(location)) {
      return null;
    }
    try {
      final uri = Uri.tryParse(location);
      if (uri == null) return null;
      final drivePath =
          windows && RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(location);
      final isUri = uri.hasScheme && !drivePath;
      if (isUri &&
          (uri.scheme != 'file' ||
              uri.hasQuery ||
              uri.hasFragment ||
              uri.userInfo.isNotEmpty ||
              uri.hasPort ||
              uri.path.endsWith('/') ||
              (uri.authority.isNotEmpty && uri.authority != 'localhost'))) {
        return null;
      }
      // Raw filesystem paths retain literal '#' and POSIX '?' characters.
      // Only a real URI gives those characters fragment/query semantics.
      if (!isUri && (uri.hasAuthority || location.endsWith('/'))) {
        return null;
      }
      final path = _localPath(location, playlistPath);
      if (path == null || RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) {
        return null;
      }
      final paths = p.Context(style: windows ? p.Style.windows : p.Style.posix);
      if (!paths.isAbsolute(path)) return null;
      // Drive-relative/root-relative paths and network/device namespaces are
      // ambiguous for an unattended M3U proposal. Explicit file selection still
      // owns those paths; never reinterpret them relative to this process.
      if (windows &&
          (!RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) ||
              path.substring(3).contains(':') ||
              RegExp(r'[<>"|?*]').hasMatch(path.substring(3)) ||
              location.endsWith(r'\'))) {
        return null;
      }
      return path;
    } on FormatException {
      return null;
    }
  }

  String export(String name, List<MusicTrack> tracks) {
    if (tracks.length > maxEntries) {
      throw const FormatException('歌单最多支持 50000 个条目');
    }
    final output = StringBuffer('#EXTM3U\n#PLAYLIST:${_singleLine(name)}\n');
    for (final track in tracks) {
      final title = track.artist.trim().isEmpty
          ? track.displayTitle
          : '${track.artist.trim()} - ${track.displayTitle}';
      output.writeln(
        '#EXTINF:${track.duration?.inSeconds ?? -1},${_singleLine(title)}',
      );
      output.writeln('#TUNEBERTH-ID:${Uri.encodeComponent(track.id)}');
      // SAF document URIs are opaque grants, not filesystem paths. Keep their
      // indexed identity rather than emitting an invalid file:///content: URI.
      final isDocumentUri = Uri.tryParse(track.filePath)?.scheme == 'content';
      if (track.isLocal && track.filePath.isNotEmpty && !isDocumentUri) {
        output.writeln(Uri.file(track.filePath, windows: windows));
      } else {
        output.writeln(
          Uri(scheme: 'tuneberth', host: 'track', pathSegments: [track.id]),
        );
      }
    }
    final text = output.toString();
    if (utf8.encode(text).length > maxBytes) {
      throw const FormatException('导出的歌单文件不能超过 4 MB');
    }
    return text;
  }

  String? _localPath(String location, String? playlistPath) {
    final context = p.Context(style: windows ? p.Style.windows : p.Style.posix);
    final isDrivePath =
        windows && RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(location);
    final uri = isDrivePath ? null : Uri.tryParse(location);
    String path;
    if (uri?.scheme == 'file') {
      try {
        path = uri!.toFilePath(windows: windows);
      } on UnsupportedError {
        return null;
      } on ArgumentError {
        return null;
      }
    } else if (uri != null && uri.hasScheme) {
      return null;
    } else {
      path = location;
    }
    if (!context.isAbsolute(path)) {
      if (playlistPath == null) return null;
      path = context.join(context.dirname(playlistPath), path);
    }
    return context.normalize(path);
  }

  static String _singleLine(String value) =>
      value.replaceAll(RegExp(r'[\r\n]'), ' ');
}
