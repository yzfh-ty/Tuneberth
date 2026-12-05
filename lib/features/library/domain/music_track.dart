import 'dart:convert';

enum MusicSourceType { cloud115, local, offline, unresolved }

final class UnresolvedMediaSourceException implements Exception {
  const UnresolvedMediaSourceException();

  @override
  String toString() => '歌曲等待重新关联，请先核对音乐来源';
}

/// Original durable identity retained while an imported media source awaits
/// verification. The library namespace never proves account ownership or a
/// filesystem/content-provider grant.
final class RestoredTrackOrigin {
  const RestoredTrackOrigin({
    required this.libraryId,
    required this.trackId,
    required this.sourceType,
    this.wasLocalIdentityPinned = false,
  });

  final String libraryId;
  final String trackId;
  final MusicSourceType sourceType;
  final bool wasLocalIdentityPinned;

  void validate() {
    if (libraryId.length != 32 ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(libraryId) ||
        trackId.isEmpty ||
        trackId.length > 512 ||
        sourceType == MusicSourceType.unresolved ||
        (wasLocalIdentityPinned && sourceType != MusicSourceType.local)) {
      throw const FormatException('恢复来源信息无效');
    }
    for (var index = 0; index < trackId.length; index++) {
      final unit = trackId.codeUnitAt(index);
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (++index >= trackId.length ||
            trackId.codeUnitAt(index) < 0xdc00 ||
            trackId.codeUnitAt(index) > 0xdfff) {
          throw const FormatException('恢复来源信息无效');
        }
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        throw const FormatException('恢复来源信息无效');
      }
    }
  }

  Map<String, Object?> toJson() {
    validate();
    return {
      'libraryId': libraryId,
      'trackId': trackId,
      'sourceType': sourceType.name,
      'wasLocalIdentityPinned': wasLocalIdentityPinned,
    };
  }

  String encode() => jsonEncode(toJson());

  static RestoredTrackOrigin fromJson(Object? value) {
    if (value is! Map ||
        value.length != 4 ||
        !value.keys.toSet().containsAll({
          'libraryId',
          'trackId',
          'sourceType',
          'wasLocalIdentityPinned',
        }) ||
        value['libraryId'] is! String ||
        value['trackId'] is! String ||
        value['sourceType'] is! String ||
        value['wasLocalIdentityPinned'] is! bool) {
      throw const FormatException('恢复来源信息无效');
    }
    final type = MusicSourceType.values
        .where((type) => type.name == value['sourceType'])
        .firstOrNull;
    if (type == null) throw const FormatException('恢复来源信息无效');
    final origin = RestoredTrackOrigin(
      libraryId: value['libraryId'] as String,
      trackId: value['trackId'] as String,
      sourceType: type,
      wasLocalIdentityPinned: value['wasLocalIdentityPinned'] as bool,
    );
    origin.validate();
    return origin;
  }

  static RestoredTrackOrigin decode(String value) {
    if (value.length > 4096) {
      throw const FormatException('恢复来源信息无效');
    }
    try {
      return fromJson(jsonDecode(value));
    } on FormatException {
      throw const FormatException('恢复来源信息无效');
    }
  }

  static RestoredTrackOrigin? tryDecode(String? value) {
    if (value == null || value.isEmpty) return null;
    try {
      return decode(value);
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is RestoredTrackOrigin &&
      libraryId == other.libraryId &&
      trackId == other.trackId &&
      sourceType == other.sourceType &&
      wasLocalIdentityPinned == other.wasLocalIdentityPinned;

  @override
  int get hashCode =>
      Object.hash(libraryId, trackId, sourceType, wasLocalIdentityPinned);
}

/// Stable library identity is independent of expiring playback URLs.
final class MusicTrack {
  const MusicTrack({
    required this.id,
    required this.sourceId,
    required this.sourceType,
    required this.title,
    this.artist = '',
    this.album = '',
    this.duration,
    this.artwork,
    this.albumArtist = '',
    this.genre = '',
    this.year = 0,
    this.trackNumber = 0,
    this.discNumber = 0,
    this.fileName = '',
    this.extension = '',
    this.fileSize = 0,
    this.sha1 = '',
    this.pickCode = '',
    this.parentId = '',
    this.filePath = '',
    this.modifiedAt = 0,
    this.fileModifiedMicros = 0,
    this.bitrate = 0,
    this.sampleRate = 0,
    this.channels = 0,
    this.lyrics = '',
    this.coverPath = '',
    this.metadataLoaded = false,
    this.isTemporary = false,
    this.localIdentityPinned = false,
    this.restoredFrom,
  });

  final String id;
  final String sourceId;
  final String title;
  final MusicSourceType sourceType;
  final String artist;
  final String album;
  final Duration? duration;
  final Uri? artwork;
  final String albumArtist;
  final String genre;
  final int year;
  final int trackNumber;
  final int discNumber;
  final String fileName;
  final String extension;
  final int fileSize;
  final String sha1;
  final String pickCode;
  final String parentId;
  final String filePath;
  final int modifiedAt;

  /// Local cache fingerprint; [modifiedAt] remains epoch seconds for sorting.
  final int fileModifiedMicros;
  final int bitrate;
  final int sampleRate;
  final int channels;
  final String lyrics;
  final String coverPath;
  final bool metadataLoaded;

  /// A one-time external grant can play in this queue, but cannot be promised
  /// as a durable library, favorite, history or restored-session entry.
  final bool isTemporary;

  /// A relocated or collision-resolved filesystem row owns an opaque business
  /// identity. Later scans must not replace it with a hash of its new path.
  final bool localIdentityPinned;

  final RestoredTrackOrigin? restoredFrom;

  String get displayTitle {
    final trimmed = title.trim();
    if (trimmed.isNotEmpty) return trimmed;
    final name = fileName.trim();
    if (name.isEmpty) return id;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  String get displayArtist => artist.trim().isEmpty ? '未知艺术家' : artist.trim();

  String get displayAlbum => album.trim().isEmpty ? '未知专辑' : album.trim();

  /// Offline copies are playable device files, but have their own source so
  /// rescanning configured folders cannot replace or remove downloads.
  bool get isLocal =>
      !needsRelink &&
      (sourceType == MusicSourceType.local ||
          sourceType == MusicSourceType.offline);

  bool get isOffline => !needsRelink && sourceType == MusicSourceType.offline;

  bool get isCloud => !needsRelink && sourceType == MusicSourceType.cloud115;

  /// An inconsistent manually constructed playable row carrying restoration
  /// provenance is quarantined too; strict storage/wire readers reject it.
  bool get needsRelink =>
      sourceType == MusicSourceType.unresolved || restoredFrom != null;

  bool get isLossless {
    final ext = extension.trim().toLowerCase();
    return const {
      'flac',
      'wav',
      'alac',
      'ape',
      'aiff',
      'aif',
      'wv',
      'dsf',
      'dff',
    }.contains(ext);
  }

  String get formatBadge {
    final ext = extension.trim().toUpperCase();
    if (needsRelink && ext.isEmpty) return '未知格式';
    if (ext.isEmpty) return isCloud ? '115' : 'LOCAL';
    return ext;
  }

  MusicTrack copyWith({
    String? id,
    String? sourceId,
    MusicSourceType? sourceType,
    String? title,
    String? artist,
    String? album,
    Duration? duration,
    bool clearDuration = false,
    Uri? artwork,
    bool clearArtwork = false,
    String? albumArtist,
    String? genre,
    int? year,
    int? trackNumber,
    int? discNumber,
    String? fileName,
    String? extension,
    int? fileSize,
    String? sha1,
    String? pickCode,
    String? parentId,
    String? filePath,
    int? modifiedAt,
    int? fileModifiedMicros,
    int? bitrate,
    int? sampleRate,
    int? channels,
    String? lyrics,
    String? coverPath,
    bool? metadataLoaded,
    bool? isTemporary,
    bool? localIdentityPinned,
    RestoredTrackOrigin? restoredFrom,
    bool clearRestoredFrom = false,
  }) {
    return MusicTrack(
      id: id ?? this.id,
      sourceId: sourceId ?? this.sourceId,
      sourceType: sourceType ?? this.sourceType,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      duration: clearDuration ? null : (duration ?? this.duration),
      artwork: clearArtwork ? null : (artwork ?? this.artwork),
      albumArtist: albumArtist ?? this.albumArtist,
      genre: genre ?? this.genre,
      year: year ?? this.year,
      trackNumber: trackNumber ?? this.trackNumber,
      discNumber: discNumber ?? this.discNumber,
      fileName: fileName ?? this.fileName,
      extension: extension ?? this.extension,
      fileSize: fileSize ?? this.fileSize,
      sha1: sha1 ?? this.sha1,
      pickCode: pickCode ?? this.pickCode,
      parentId: parentId ?? this.parentId,
      filePath: filePath ?? this.filePath,
      modifiedAt: modifiedAt ?? this.modifiedAt,
      fileModifiedMicros: fileModifiedMicros ?? this.fileModifiedMicros,
      bitrate: bitrate ?? this.bitrate,
      sampleRate: sampleRate ?? this.sampleRate,
      channels: channels ?? this.channels,
      lyrics: lyrics ?? this.lyrics,
      coverPath: coverPath ?? this.coverPath,
      metadataLoaded: metadataLoaded ?? this.metadataLoaded,
      isTemporary: isTemporary ?? this.isTemporary,
      localIdentityPinned: localIdentityPinned ?? this.localIdentityPinned,
      restoredFrom: clearRestoredFrom
          ? null
          : restoredFrom ?? this.restoredFrom,
    );
  }
}
