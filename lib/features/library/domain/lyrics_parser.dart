final class LyricLine {
  const LyricLine({required this.text, this.timestamp});

  final String text;
  final Duration? timestamp;
}

final class ParsedLyrics {
  const ParsedLyrics({required this.lines, required this.isSynced});

  static const empty = ParsedLyrics(lines: [], isSynced: false);

  final List<LyricLine> lines;
  final bool isSynced;

  bool get isEmpty => lines.isEmpty;
  bool get isNotEmpty => lines.isNotEmpty;

  /// Binary searches the currently active synced lyric line at [position].
  int activeLineIndexAt(Duration position) {
    if (!isSynced || lines.isEmpty) return -1;
    final targetMs = position.inMilliseconds;
    var low = 0;
    var high = lines.length - 1;
    var result = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final lineMs = lines[mid].timestamp?.inMilliseconds ?? 0;
      if (lineMs <= targetMs) {
        result = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return result;
  }
}

/// Parses synchronized LRC lyrics (`[mm:ss.xx]`) as well as plain unsynced text.
abstract final class LyricsParser {
  static final _timestampPattern = RegExp(
    r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]',
  );
  static final _offsetPattern = RegExp(
    r'^\[offset:([+-]?\d+)\]$',
    caseSensitive: false,
  );
  static final _metadataTagPattern = RegExp(
    r'^\[(ti|ar|al|by|re|ve|length):.*\]$',
    caseSensitive: false,
  );

  static ParsedLyrics parse(String rawText) {
    final normalized = rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (normalized.trim().isEmpty) return ParsedLyrics.empty;

    var offsetMs = 0;
    final syncedLines = <LyricLine>[];
    final plainLines = <LyricLine>[];

    for (final rawLine in normalized.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      final offsetMatch = _offsetPattern.firstMatch(line);
      if (offsetMatch != null) {
        offsetMs = int.tryParse(offsetMatch.group(1) ?? '') ?? 0;
        continue;
      }

      if (_metadataTagPattern.hasMatch(line)) {
        continue;
      }

      final matches = _timestampPattern.allMatches(line).toList();
      if (matches.isEmpty) {
        plainLines.add(LyricLine(text: line));
        continue;
      }

      final text = line.replaceAll(_timestampPattern, '').trim();
      for (final match in matches) {
        final minutes = int.parse(match.group(1)!);
        final seconds = int.parse(match.group(2)!);
        final fractionRaw = match.group(3) ?? '';
        final millis = switch (fractionRaw.length) {
          0 => 0,
          1 => int.parse(fractionRaw) * 100,
          2 => int.parse(fractionRaw) * 10,
          _ => int.parse(fractionRaw.substring(0, 3)),
        };
        final totalMs = (minutes * 60 + seconds) * 1000 + millis;
        syncedLines.add(
          LyricLine(
            text: text.isEmpty ? '···' : text,
            timestamp: Duration(milliseconds: totalMs < 0 ? 0 : totalMs),
          ),
        );
      }
    }

    if (syncedLines.isNotEmpty) {
      // LRC offset is a document-wide tag, including when it follows lyrics.
      final adjusted = [
        for (final line in syncedLines)
          LyricLine(
            text: line.text,
            timestamp: Duration(
              milliseconds: (line.timestamp!.inMilliseconds + offsetMs).clamp(
                0,
                1 << 53,
              ),
            ),
          ),
      ];
      adjusted.sort((a, b) {
        final aMs = a.timestamp?.inMilliseconds ?? 0;
        final bMs = b.timestamp?.inMilliseconds ?? 0;
        return aMs.compareTo(bMs);
      });
      return ParsedLyrics(lines: adjusted, isSynced: true);
    }

    return ParsedLyrics(lines: plainLines, isSynced: false);
  }
}
