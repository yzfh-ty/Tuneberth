import '../../features/library/domain/music_track.dart';
import '../../features/playback/domain/playback_source.dart';
import '../backup/backup_restore_identity.dart';
import '../network/open115_models.dart';
import '../network/cloud115_content_identity.dart';
import 'owner_rpc.dart';

/// Version-one wire models. All fields are explicit, including nullable ones;
/// malformed or oversized models fail rather than becoming partial metadata.
abstract final class OwnerModelCodec {
  static const maximumInteger = 9007199254740991;
  static const maximumTextLength = 64 * 1024;
  static const maximumLyricsLength = 512 * 1024;
  static const maximumCollectionLength = 100000;

  static Map<String, Object?> object(Object? value) {
    if (value is! Map || value.keys.any((key) => key is! String)) {
      throw const OwnerProtocolException();
    }
    return Map<String, Object?>.from(value);
  }

  static String text(
    Map<String, Object?> value,
    String key, {
    int maxLength = maximumTextLength,
  }) {
    final result = value[key];
    if (result is! String || result.length > maxLength) {
      throw const OwnerProtocolException();
    }
    return result;
  }

  static int integer(
    Map<String, Object?> value,
    String key, {
    int min = 0,
    int max = maximumInteger,
  }) {
    final result = value[key];
    if (result is! int || result < min || result > max) {
      throw const OwnerProtocolException();
    }
    return result;
  }

  static bool boolean(Map<String, Object?> value, String key) {
    final result = value[key];
    if (result is! bool) throw const OwnerProtocolException();
    return result;
  }

  static void fields(Map<String, Object?> value, Set<String> keys) {
    if (value.length != keys.length || !keys.containsAll(value.keys)) {
      throw const OwnerProtocolException();
    }
  }

  static List<Object?> list(Object? value) {
    if (value is! List || value.length > maximumCollectionLength) {
      throw const OwnerProtocolException();
    }
    return List<Object?>.of(value);
  }

  static Map<String, Object?> contentIdentity(Cloud115ContentIdentity value) {
    if (value.ownerBootId != null) throw const OwnerProtocolException();
    final result = <String, Object?>{
      'fileId': value.file.fileId,
      'sha1': value.file.sha1,
      'byteSize': value.file.byteSize,
      'userId': value.userId,
      'authorizationGeneration': value.authorizationGeneration,
      'sessionEpoch': value.sessionEpoch,
      'appId': value.appId,
    };
    readContentIdentity(result);
    return result;
  }

  static Cloud115ContentIdentity readContentIdentity(Object? value) {
    final map = object(value);
    fields(map, const {
      'fileId',
      'sha1',
      'byteSize',
      'userId',
      'authorizationGeneration',
      'sessionEpoch',
      'appId',
    });
    try {
      return Cloud115ContentIdentity(
        file: Cloud115FileContent(
          fileId: text(map, 'fileId', maxLength: 512),
          sha1: text(map, 'sha1', maxLength: 40),
          byteSize: integer(map, 'byteSize', min: 1),
        ),
        userId: text(map, 'userId', maxLength: 256),
        authorizationGeneration: integer(
          map,
          'authorizationGeneration',
          min: 1,
        ),
        sessionEpoch: integer(map, 'sessionEpoch'),
        appId: text(map, 'appId', maxLength: 256),
      );
    } on FormatException {
      throw const OwnerProtocolException();
    }
  }

  static const _trackKeys = {
    'id',
    'sourceId',
    'sourceType',
    'title',
    'artist',
    'album',
    'durationMicros',
    'artwork',
    'albumArtist',
    'genre',
    'year',
    'trackNumber',
    'discNumber',
    'fileName',
    'extension',
    'fileSize',
    'sha1',
    'pickCode',
    'parentId',
    'filePath',
    'modifiedAt',
    'fileModifiedMicros',
    'bitrate',
    'sampleRate',
    'channels',
    'lyrics',
    'coverPath',
    'metadataLoaded',
    'isTemporary',
    'localIdentityPinned',
    'restoredFrom',
  };

  static Map<String, Object?> track(MusicTrack value) {
    final result = <String, Object?>{
      'id': value.id,
      'sourceId': value.sourceId,
      'sourceType': value.sourceType.name,
      'title': value.title,
      'artist': value.artist,
      'album': value.album,
      'durationMicros': value.duration?.inMicroseconds,
      'artwork': value.artwork?.toString(),
      'albumArtist': value.albumArtist,
      'genre': value.genre,
      'year': value.year,
      'trackNumber': value.trackNumber,
      'discNumber': value.discNumber,
      'fileName': value.fileName,
      'extension': value.extension,
      'fileSize': value.fileSize,
      'sha1': value.sha1,
      'pickCode': value.pickCode,
      'parentId': value.parentId,
      'filePath': value.filePath,
      'modifiedAt': value.modifiedAt,
      'fileModifiedMicros': value.fileModifiedMicros,
      'bitrate': value.bitrate,
      'sampleRate': value.sampleRate,
      'channels': value.channels,
      'lyrics': value.lyrics,
      'coverPath': value.coverPath,
      'metadataLoaded': value.metadataLoaded,
      'isTemporary': value.isTemporary,
      'localIdentityPinned': value.localIdentityPinned,
      'restoredFrom': value.restoredFrom?.toJson(),
    };
    readTrack(result);
    return result;
  }

  static MusicTrack readTrack(Object? value) {
    final map = object(value);
    fields(map, _trackKeys);
    final typeName = text(map, 'sourceType', maxLength: 16);
    final sourceType = MusicSourceType.values
        .where((item) => item.name == typeName)
        .firstOrNull;
    if (sourceType == null) throw const OwnerProtocolException();
    final RestoredTrackOrigin? restoredFrom;
    try {
      restoredFrom = map['restoredFrom'] == null
          ? null
          : RestoredTrackOrigin.fromJson(map['restoredFrom']);
    } on FormatException {
      throw const OwnerProtocolException();
    }
    if ((sourceType == MusicSourceType.unresolved) != (restoredFrom != null)) {
      throw const OwnerProtocolException();
    }
    final id = _identity(map, 'id');
    final localIdentityPinned = boolean(map, 'localIdentityPinned');
    if (localIdentityPinned && sourceType != MusicSourceType.local) {
      throw const OwnerProtocolException();
    }
    if (restoredFrom != null &&
        (localIdentityPinned ||
            id !=
                backupRestoredTrackId(
                  restoredFrom.libraryId,
                  restoredFrom.trackId,
                ))) {
      throw const OwnerProtocolException();
    }
    final duration = map['durationMicros'] == null
        ? null
        : Duration(microseconds: integer(map, 'durationMicros'));
    final artwork = map['artwork'] == null
        ? null
        : _uri(text(map, 'artwork', maxLength: 32 * 1024));
    return MusicTrack(
      id: id,
      sourceId: text(map, 'sourceId', maxLength: 32 * 1024),
      sourceType: sourceType,
      title: text(map, 'title'),
      artist: text(map, 'artist'),
      album: text(map, 'album'),
      duration: duration,
      artwork: artwork,
      albumArtist: text(map, 'albumArtist'),
      genre: text(map, 'genre'),
      year: integer(map, 'year', max: 9999),
      trackNumber: integer(map, 'trackNumber', max: 1000000),
      discNumber: integer(map, 'discNumber', max: 1000000),
      fileName: text(map, 'fileName'),
      extension: text(map, 'extension', maxLength: 64),
      fileSize: integer(map, 'fileSize'),
      sha1: text(map, 'sha1', maxLength: 128),
      pickCode: text(map, 'pickCode', maxLength: 4096),
      parentId: text(map, 'parentId', maxLength: 4096),
      filePath: text(map, 'filePath', maxLength: 32 * 1024),
      modifiedAt: integer(map, 'modifiedAt'),
      fileModifiedMicros: integer(map, 'fileModifiedMicros'),
      bitrate: integer(map, 'bitrate', max: 1000000000),
      sampleRate: integer(map, 'sampleRate', max: 10000000),
      channels: integer(map, 'channels', max: 1024),
      lyrics: text(map, 'lyrics', maxLength: maximumLyricsLength),
      coverPath: text(map, 'coverPath', maxLength: 32 * 1024),
      metadataLoaded: boolean(map, 'metadataLoaded'),
      isTemporary: boolean(map, 'isTemporary'),
      localIdentityPinned: localIdentityPinned,
      restoredFrom: restoredFrom,
    );
  }

  static Map<String, Object?> folder(CloudFolder value) {
    final result = <String, Object?>{
      'id': value.id,
      'parentId': value.parentId,
      'name': value.name,
    };
    readFolder(result);
    return result;
  }

  static CloudFolder readFolder(Object? value) {
    final map = object(value);
    fields(map, const {'id', 'parentId', 'name'});
    return CloudFolder(
      id: _identity(map, 'id'),
      parentId: text(map, 'parentId', maxLength: 4096),
      name: text(map, 'name'),
    );
  }

  static Map<String, Object?> source(PlaybackSource value) {
    final result = <String, Object?>{
      'trackId': value.trackId,
      'uri': value.uri.toString(),
      'headers': Map<String, String>.of(value.headers),
      'expiresAtMicros': value.expiresAt?.microsecondsSinceEpoch,
    };
    readSource(result);
    return result;
  }

  static PlaybackSource readSource(Object? value) {
    final map = object(value);
    fields(map, const {'trackId', 'uri', 'headers', 'expiresAtMicros'});
    final uri = _uri(text(map, 'uri', maxLength: 32 * 1024));
    if (!const {
          'http',
          'https',
          'file',
          'content',
          'fd',
        }.contains(uri.scheme) ||
        ((uri.scheme == 'http' || uri.scheme == 'https') &&
            (uri.host.isEmpty || uri.userInfo.isNotEmpty)) ||
        (uri.scheme == 'file' && uri.path.isEmpty) ||
        (uri.scheme == 'content' && uri.authority.isEmpty) ||
        (uri.scheme == 'fd' &&
            (int.tryParse(uri.host) == null ||
                int.parse(uri.host) < 0 ||
                uri.path.isNotEmpty))) {
      throw const OwnerProtocolException();
    }
    final headers = object(map['headers']);
    if (headers.length > 64) throw const OwnerProtocolException();
    final decodedHeaders = <String, String>{};
    final normalizedNames = <String>{};
    for (final key in headers.keys) {
      if (key.isEmpty ||
          key.length > 128 ||
          !RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$").hasMatch(key) ||
          !normalizedNames.add(key.toLowerCase())) {
        throw const OwnerProtocolException();
      }
      final value = text(headers, key, maxLength: 16 * 1024);
      if (value.contains('\r') ||
          value.contains('\n') ||
          value.contains('\u0000')) {
        throw const OwnerProtocolException();
      }
      decodedHeaders[key] = value;
    }
    return PlaybackSource(
      trackId: _identity(map, 'trackId'),
      uri: uri,
      headers: decodedHeaders,
      expiresAt: map['expiresAtMicros'] == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(
              integer(map, 'expiresAtMicros'),
              isUtc: true,
            ),
    );
  }

  static String _identity(Map<String, Object?> value, String key) {
    final result = text(value, key, maxLength: 4096);
    if (result.isEmpty) throw const OwnerProtocolException();
    return result;
  }

  static Uri _uri(String value) {
    final uri = Uri.tryParse(value);
    if (value.isEmpty ||
        value.contains(RegExp(r'[\x00-\x20\x7f]')) ||
        uri == null ||
        uri.toString() != value) {
      throw const OwnerProtocolException();
    }
    return uri;
  }
}
