import 'dart:convert';

import 'music_track.dart';

/// User labels are separate from source metadata and never identify a file.
/// Null follows the source; an empty string or zero is an explicit clear.
final class TrackMetadataOverride {
  static const maximumByteSize = 9007199254740991;
  static final _projectionSources = Expando<MusicTrack>();

  /// Local projection provenance, not a source authorization. Weak keys keep
  /// discarded UI/queue objects from retaining old library snapshots forever.
  /// This information never enters a wire model or a persisted track record.
  static MusicTrack originalSourceOf(MusicTrack track) =>
      _projectionSources[track] ?? track;
  const TrackMetadataOverride({
    required this.sha1,
    required this.byteSize,
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.genre,
    this.year,
    this.trackNumber,
    this.discNumber,
  });

  final String sha1;
  final int byteSize;
  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final String? genre;
  final int? year;
  final int? trackNumber;
  final int? discNumber;

  bool get isEmpty =>
      title == null &&
      artist == null &&
      album == null &&
      albumArtist == null &&
      genre == null &&
      year == null &&
      trackNumber == null &&
      discNumber == null;

  bool matches(MusicTrack track) =>
      !track.isTemporary &&
      track.fileSize == byteSize &&
      track.sha1.toLowerCase() == sha1;

  void validate() {
    if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(sha1) ||
        byteSize <= 0 ||
        byteSize > maximumByteSize) {
      throw const FormatException('歌曲信息覆盖无效');
    }
    for (final text in [title, artist, album, albumArtist, genre]) {
      if (text == null) continue;
      if (text.length > 4096 || text.contains('\u0000')) {
        throw const FormatException('歌曲信息过长或无效');
      }
      for (var i = 0; i < text.length; i++) {
        final unit = text.codeUnitAt(i);
        if (unit >= 0xd800 && unit <= 0xdbff) {
          if (++i >= text.length ||
              text.codeUnitAt(i) < 0xdc00 ||
              text.codeUnitAt(i) > 0xdfff) {
            throw const FormatException('歌曲信息无效');
          }
        } else if (unit >= 0xdc00 && unit <= 0xdfff) {
          throw const FormatException('歌曲信息无效');
        }
      }
    }
    for (final number in [year, trackNumber, discNumber]) {
      if (number != null && (number < 0 || number > 9999)) {
        throw const FormatException('年份、音轨号或碟号无效');
      }
    }
  }

  MusicTrack apply(MusicTrack source) {
    if (!matches(source)) return source;
    final original = originalSourceOf(source);
    if (isEmpty) return original;
    final projection = original.copyWith(
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      genre: genre,
      year: year,
      trackNumber: trackNumber,
      discNumber: discNumber,
    );
    _projectionSources[projection] = original;
    return projection;
  }

  Map<String, Object?> toJson() {
    validate();
    return {
      'sha1': sha1,
      'byteSize': byteSize,
      'title': title,
      'artist': artist,
      'album': album,
      'albumArtist': albumArtist,
      'genre': genre,
      'year': year,
      'trackNumber': trackNumber,
      'discNumber': discNumber,
    };
  }

  String encode() => jsonEncode(toJson());

  static TrackMetadataOverride fromJson(Object? value) {
    const keys = {
      'sha1',
      'byteSize',
      'title',
      'artist',
      'album',
      'albumArtist',
      'genre',
      'year',
      'trackNumber',
      'discNumber',
    };
    if (value is! Map ||
        value.length != keys.length ||
        !keys.containsAll(value.keys) ||
        value['sha1'] is! String ||
        value['byteSize'] is! int) {
      throw const FormatException('歌曲信息覆盖无效');
    }
    for (final key in ['title', 'artist', 'album', 'albumArtist', 'genre']) {
      if (value[key] != null && value[key] is! String) {
        throw const FormatException('歌曲信息覆盖无效');
      }
    }
    for (final key in ['year', 'trackNumber', 'discNumber']) {
      if (value[key] != null && value[key] is! int) {
        throw const FormatException('歌曲信息覆盖无效');
      }
    }
    final result = TrackMetadataOverride(
      sha1: value['sha1'] as String,
      byteSize: value['byteSize'] as int,
      title: value['title'] as String?,
      artist: value['artist'] as String?,
      album: value['album'] as String?,
      albumArtist: value['albumArtist'] as String?,
      genre: value['genre'] as String?,
      year: value['year'] as int?,
      trackNumber: value['trackNumber'] as int?,
      discNumber: value['discNumber'] as int?,
    );
    result.validate();
    return result;
  }

  static TrackMetadataOverride decode(String value) {
    if (value.length > 128 * 1024) {
      throw const FormatException('歌曲信息覆盖过长');
    }
    return fromJson(jsonDecode(value));
  }

  @override
  bool operator ==(Object other) =>
      other is TrackMetadataOverride &&
      sha1 == other.sha1 &&
      byteSize == other.byteSize &&
      title == other.title &&
      artist == other.artist &&
      album == other.album &&
      albumArtist == other.albumArtist &&
      genre == other.genre &&
      year == other.year &&
      trackNumber == other.trackNumber &&
      discNumber == other.discNumber;

  @override
  int get hashCode => Object.hash(
    sha1,
    byteSize,
    title,
    artist,
    album,
    albumArtist,
    genre,
    year,
    trackNumber,
    discNumber,
  );
}

final class MetadataOverrideConflict implements Exception {
  const MetadataOverrideConflict();

  @override
  String toString() => '歌曲信息或来源已发生变化，请重新打开编辑窗口';
}

bool sameMetadataEditSource(MusicTrack a, MusicTrack b) =>
    a.id == b.id &&
    a.sourceType == b.sourceType &&
    a.sourceId == b.sourceId &&
    a.filePath == b.filePath &&
    a.sha1.toLowerCase() == b.sha1.toLowerCase() &&
    a.fileSize == b.fileSize &&
    a.modifiedAt == b.modifiedAt &&
    a.fileModifiedMicros == b.fileModifiedMicros &&
    a.pickCode == b.pickCode &&
    a.parentId == b.parentId &&
    a.restoredFrom == b.restoredFrom &&
    a.title == b.title &&
    a.artist == b.artist &&
    a.album == b.album &&
    a.albumArtist == b.albumArtist &&
    a.genre == b.genre &&
    a.year == b.year &&
    a.trackNumber == b.trackNumber &&
    a.discNumber == b.discNumber;
