import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../../features/library/domain/music_track.dart';
import '../../features/library/domain/track_metadata_override.dart';
import '../../features/playback/domain/crossfade_control.dart';
import '../../features/playback/domain/equalizer_settings.dart';
import '../../features/playback/domain/playback_engine.dart';
import '../../features/playback/domain/playback_session_snapshot.dart';
import '../../features/playback/domain/replay_gain_settings.dart';
import '../storage/app_preferences_snapshot.dart';
import '../storage/music_database_snapshot.dart';
import 'backup_restore_identity.dart';

/// Logical user data only. A decoded archive does not authorize any media
/// source, prove cloud-account ownership, or grant access to a saved path.
/// Capture coordination and restore decisions belong to their own services.
final class BackupArchive {
  const BackupArchive({
    required this.sourceLibraryId,
    required this.createdAtMillis,
    required this.database,
    required this.preferences,
  });

  /// Stable library provenance for repeated playlist imports. This is never
  /// an account ID, a source grant, or proof that a cloud row is still owned.
  final String sourceLibraryId;
  final int createdAtMillis;
  final MusicDatabaseBackupSnapshot database;
  final AppPreferencesSnapshot preferences;
}

enum BackupArchiveFailure {
  invalid,
  unsupportedVersion,
  tooLarge,
  checksumMismatch,
}

/// Fixed user-facing text deliberately excludes decoded values and paths.
final class BackupArchiveException implements Exception {
  const BackupArchiveException(this.reason);

  final BackupArchiveFailure reason;

  String get message => switch (reason) {
    BackupArchiveFailure.invalid => '备份文件无效，请选择完整的 Tuneberth 备份',
    BackupArchiveFailure.unsupportedVersion => '备份版本暂不受支持，请更新应用后重试',
    BackupArchiveFailure.tooLarge => '备份数据超过支持的大小或数量限制',
    BackupArchiveFailure.checksumMismatch => '备份校验失败，文件可能已损坏',
  };

  @override
  String toString() => message;
}

/// Versions 1–3 use a UTF-8 JSON envelope with exactly four keys: format, version,
/// payload and sha256. The payload is a JSON *string*, so its SHA-256 covers the
/// exact UTF-8 bytes without relying on another implementation's JSON ordering
/// or number formatting. The checksum detects damage; it is not a signature,
/// encryption, or evidence that an imported archive can be trusted.
///
/// Limits are checked before JSON allocation, then again on the typed records.
/// Unknown fields and duplicate JSON keys fail rather than being discarded.
/// Lists retain their original order, including queue duplicates and sparse
/// playlist positions. Signed database metadata is retained without clamping.
final class BackupArchiveCodec {
  const BackupArchiveCodec();

  static const format = 'tuneberth.backup';
  static const version = 4;
  static const maxArchiveBytes = 64 * 1024 * 1024;
  static const maxPayloadBytes = 32 * 1024 * 1024;
  static const maxStringCodeUnits = 1024 * 1024;
  static const maxTracks = 100000;
  static const maxCollectionRows = 500000;
  static const maxRoots = 10000;
  static const maxIdentityCodeUnits = 512;
  static const maxJsonDepth = 16;
  static const maxPreferencesBytes = 8 * 1024 * 1024;

  /// Deterministic portable target stored in the SQLite restore journal. It
  /// uses the same strict field contract as archives and never contains owner,
  /// account, output-device, grant or download state.
  static String encodePreferences(AppPreferencesSnapshot preferences) {
    try {
      final value = _writePreferences(preferences);
      _readPreferences(value);
      return utf8.decode(_encodeBounded(value, maxPreferencesBytes));
    } on FormatException {
      _invalid();
    } on ArgumentError {
      _invalid();
    }
  }

  static AppPreferencesSnapshot decodePreferences(String value) {
    try {
      if (value.length > maxPreferencesBytes ||
          utf8.encode(value).length > maxPreferencesBytes) {
        _tooLarge();
      }
      return _readPreferences(_parseJson(value));
    } on FormatException {
      _invalid();
    } on ArgumentError {
      _invalid();
    }
  }

  Uint8List encode(BackupArchive archive) => _encodeArchive(archive, version);

  /// Exact v2 canonical bytes for looking up receipts written before v3.
  /// Never discard references to manufacture a legacy receipt match.
  Uint8List? previousVersionBytes(BackupArchive archive) =>
      archive.database.trackReferences.isEmpty &&
          archive.database.metadataOverrides.isEmpty
      ? _encodeArchive(archive, 2)
      : null;

  /// Exact historical canonical bytes only when no user labels are discarded.
  Iterable<Uint8List> legacyVersionBytes(BackupArchive archive) sync* {
    if (archive.database.metadataOverrides.isNotEmpty) return;
    yield _encodeArchive(archive, 3);
    final v2 = previousVersionBytes(archive);
    if (v2 != null) yield v2;
  }

  Uint8List _encodeArchive(BackupArchive archive, int archiveVersion) {
    try {
      _checkDatabaseCounts(archive.database);
      final payloadValue = _writeArchive(
        archive,
        archiveVersion: archiveVersion,
      );
      // Export follows precisely the same contract as import. In particular,
      // no constructors' tolerant defaults may silently repair invalid input.
      _readArchive(payloadValue, archiveVersion: archiveVersion);
      final payloadBytes = _encodeBounded(payloadValue, maxPayloadBytes);
      final payload = utf8.decode(payloadBytes);
      return _encodeBounded({
        'format': format,
        'version': archiveVersion,
        'payload': payload,
        'sha256': sha256.convert(payloadBytes).toString(),
      }, maxArchiveBytes);
    } on FormatException {
      _invalid();
    } on ArgumentError {
      _invalid();
    }
  }

  static void _checkDatabaseCounts(MusicDatabaseBackupSnapshot database) {
    if (database.tracks.length > maxTracks ||
        database.metadataOverrides.length > maxTracks ||
        (database.localRoots?.length ?? 0) > maxRoots ||
        database.tracks.length +
                database.favorites.length +
                database.playlists.length +
                database.playlistItems.length +
                database.history.length +
                database.reservedIdentityIds.length +
                database.restoredIdentityReservations.length +
                database.restoredPlaylistTombstones.length +
                database.trackReferences.length +
                database.metadataOverrides.length >
            maxCollectionRows) {
      _tooLarge();
    }
  }

  static Uint8List _encodeBounded(Object? value, int maximumBytes) {
    final sink = _BoundedByteSink(maximumBytes);
    final encoder = JsonUtf8Encoder().startChunkedConversion(sink);
    encoder.add(value);
    encoder.close();
    return sink.bytes.takeBytes();
  }

  BackupArchive decode(List<int> bytes) {
    if (bytes.length > maxArchiveBytes) _tooLarge();
    if (bytes.any((byte) => byte < 0 || byte > 255)) _invalid();
    try {
      final text = utf8.decode(bytes, allowMalformed: false);
      final envelope = _object(
        _parseJson(text, maxStringLength: maxArchiveBytes),
        const {'format', 'version', 'payload', 'sha256'},
      );
      if (envelope['format'] != format || envelope['version'] is! int) {
        _invalid();
      }
      final archiveVersion = envelope['version'] as int;
      if (!const {1, 2, 3, version}.contains(archiveVersion)) {
        throw const BackupArchiveException(
          BackupArchiveFailure.unsupportedVersion,
        );
      }
      final payload = _string(envelope['payload'], maximum: maxPayloadBytes);
      final payloadBytes = utf8.encode(payload);
      if (payloadBytes.length > maxPayloadBytes) _tooLarge();
      final digest = _string(envelope['sha256'], maximum: 64);
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) _invalid();
      if (sha256.convert(payloadBytes).toString() != digest) {
        throw const BackupArchiveException(
          BackupArchiveFailure.checksumMismatch,
        );
      }
      return _readArchive(_parseJson(payload), archiveVersion: archiveVersion);
    } on FormatException {
      _invalid();
    } on ArgumentError {
      _invalid();
    }
  }

  static Map<String, Object?> _writeArchive(
    BackupArchive archive, {
    int archiveVersion = version,
  }) => {
    'sourceLibraryId': archive.sourceLibraryId,
    'createdAtMillis': archive.createdAtMillis,
    'database': _writeDatabase(
      archive.database,
      archiveVersion: archiveVersion,
    ),
    'preferences': _writePreferences(archive.preferences),
  };

  static BackupArchive _readArchive(
    Object? value, {
    int archiveVersion = version,
  }) {
    final object = _object(value, const {
      'sourceLibraryId',
      'createdAtMillis',
      'database',
      'preferences',
    });
    final sourceLibraryId = _string(object['sourceLibraryId'], maximum: 32);
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(sourceLibraryId)) _invalid();
    return BackupArchive(
      sourceLibraryId: sourceLibraryId,
      createdAtMillis: _integer(object['createdAtMillis'], minimum: 0),
      database: _readDatabase(
        object['database'],
        sourceLibraryId: sourceLibraryId,
        archiveVersion: archiveVersion,
      ),
      preferences: _readPreferences(object['preferences']),
    );
  }

  static Map<String, Object?> _writeDatabase(
    MusicDatabaseBackupSnapshot snapshot, {
    required int archiveVersion,
  }) => {
    'catalogRevision': snapshot.catalogRevision,
    'localRevision': snapshot.localRevision,
    'tracks': [for (final record in snapshot.tracks) _writeTrack(record)],
    if (archiveVersion >= 4)
      'metadataOverrides': [
        for (final record in snapshot.metadataOverrides)
          {
            'trackId': record.trackId,
            'value': record.value.toJson(),
            'updatedAtMillis': record.updatedAtMillis,
          },
      ],
    'favorites': [
      for (final record in snapshot.favorites)
        {'trackId': record.trackId, 'createdAtMillis': record.createdAtMillis},
    ],
    'playlists': [
      for (final record in snapshot.playlists)
        {
          'id': record.id,
          'name': record.name,
          'createdAtMillis': record.createdAtMillis,
          'updatedAtMillis': record.updatedAtMillis,
          'originLibraryId': record.originLibraryId,
          'originPlaylistId': record.originPlaylistId,
        },
    ],
    'playlistItems': [
      for (final record in snapshot.playlistItems)
        {
          'playlistId': record.playlistId,
          'trackId': record.trackId,
          'position': record.position,
        },
    ],
    'history': [
      for (final record in snapshot.history)
        {
          'trackId': record.trackId,
          'lastPositionMs': record.lastPositionMs,
          'playCount': record.playCount,
          'lastPlayedAtMillis': record.lastPlayedAtMillis,
        },
    ],
    'localRoots': snapshot.localRoots,
    'reservedIdentityIds': snapshot.reservedIdentityIds.toList(),
    'restoredIdentityReservations': [
      for (final origin in snapshot.restoredIdentityReservations)
        origin.toJson(),
    ],
    'restoredPlaylistTombstones': [
      for (final origin in snapshot.restoredPlaylistTombstones)
        {'libraryId': origin.libraryId, 'playlistId': origin.playlistId},
    ],
    if (archiveVersion >= 3)
      'trackReferences': [
        for (final entry in snapshot.trackReferences.entries)
          {'id': entry.key, 'reference': entry.value.toJson()},
      ],
  };

  static MusicDatabaseBackupSnapshot _readDatabase(
    Object? value, {
    required String sourceLibraryId,
    required int archiveVersion,
  }) {
    final object = _object(value, {
      'catalogRevision',
      'localRevision',
      'tracks',
      'favorites',
      'playlists',
      'playlistItems',
      'history',
      'localRoots',
      'reservedIdentityIds',
      if (archiveVersion >= 2) 'restoredIdentityReservations',
      if (archiveVersion >= 2) 'restoredPlaylistTombstones',
      if (archiveVersion >= 3) 'trackReferences',
      if (archiveVersion >= 4) 'metadataOverrides',
    });
    final rawTracks = _list(object['tracks'], maximum: maxTracks);
    final rawFavorites = _list(object['favorites']);
    final rawPlaylists = _list(object['playlists']);
    final rawItems = _list(object['playlistItems']);
    final rawHistory = _list(object['history']);
    final rawReservations = _list(object['reservedIdentityIds']);
    final rawRestoredReservations = archiveVersion >= 2
        ? _list(object['restoredIdentityReservations'])
        : const <Object?>[];
    final rawPlaylistTombstones = archiveVersion >= 2
        ? _list(object['restoredPlaylistTombstones'])
        : const <Object?>[];
    final rawReferences = archiveVersion >= 3
        ? _list(object['trackReferences'])
        : const <Object?>[];
    if (rawTracks.length +
            rawFavorites.length +
            rawPlaylists.length +
            rawItems.length +
            rawHistory.length +
            rawReservations.length +
            rawRestoredReservations.length +
            rawPlaylistTombstones.length +
            rawReferences.length >
        maxCollectionRows) {
      _tooLarge();
    }
    final tracks = [
      for (final raw in rawTracks)
        _readTrack(raw, archiveVersion: archiveVersion),
    ];
    final trackIds = <String>{};
    for (final track in tracks) {
      if (!trackIds.add(track.track.id)) _invalid();
    }
    final references = <String, RestoredTrackReference>{};
    final canonicalReferences = <String, RestoredTrackReference>{};
    void retainReference(RestoredTrackReference reference) {
      reference.validate();
      final previous = canonicalReferences[reference.mappedId];
      canonicalReferences[reference.mappedId] = previous == null
          ? reference
          : previous.mergedWith(reference);
    }

    for (final raw in rawReferences) {
      final row = _object(raw, const {'id', 'reference'});
      final id = _identity(row['id']);
      if (references.containsKey(id)) _invalid();
      final reference = RestoredTrackReference.fromJson(row['reference']);
      references[id] = reference;
      retainReference(reference);
    }
    // Keep the legacy codec's acceptance domain when reading/re-encoding v1/v2.
    // V3 introduces canonical reference consistency. Restore still rejects a
    // contradictory legacy identity before applying any library mutation.
    if (archiveVersion >= 3) {
      for (final record in tracks) {
        final origin = backupTrackOrigin(sourceLibraryId, record.track);
        final reference = RestoredTrackReference(
          libraryId: origin.libraryId,
          trackId: origin.trackId,
          knownOrigin: origin,
        );
        final explicit = references[record.track.id];
        if (explicit != null) explicit.mergedWith(reference);
        retainReference(reference);
      }
    }
    final favoriteIds = <String>{};
    final favorites = <BackupFavoriteRecord>[];
    for (final raw in rawFavorites) {
      final row = _object(raw, const {'trackId', 'createdAtMillis'});
      final id = _identity(row['trackId']);
      if (!trackIds.contains(id) || !favoriteIds.add(id)) _invalid();
      favorites.add(
        BackupFavoriteRecord(
          trackId: id,
          createdAtMillis: _integer(row['createdAtMillis']),
        ),
      );
    }
    final playlistIds = <int>{};
    final playlists = <BackupPlaylistRecord>[];
    for (final raw in rawPlaylists) {
      final row = _object(raw, {
        'id',
        'name',
        'createdAtMillis',
        'updatedAtMillis',
        if (archiveVersion >= 2) ...{'originLibraryId', 'originPlaylistId'},
      });
      final id = _integer(row['id'], minimum: 1);
      if (!playlistIds.add(id)) _invalid();
      final rawOriginLibrary = row['originLibraryId'];
      final rawOriginPlaylist = row['originPlaylistId'];
      if ((rawOriginLibrary == null) != (rawOriginPlaylist == null)) _invalid();
      final originLibraryId = rawOriginLibrary == null
          ? null
          : _string(rawOriginLibrary, maximum: 32);
      final originPlaylistId = rawOriginPlaylist == null
          ? null
          : _integer(rawOriginPlaylist, minimum: 1);
      if (originLibraryId != null &&
          !RegExp(r'^[0-9a-f]{32}$').hasMatch(originLibraryId)) {
        _invalid();
      }
      playlists.add(
        BackupPlaylistRecord(
          id: id,
          name: _string(row['name']),
          createdAtMillis: _integer(row['createdAtMillis']),
          updatedAtMillis: _integer(row['updatedAtMillis']),
          originLibraryId: originLibraryId,
          originPlaylistId: originPlaylistId,
        ),
      );
    }
    final playlistTombstones = <BackupPlaylistOriginTombstone>[];
    final playlistTombstoneKeys = <(String, int)>{};
    for (final raw in rawPlaylistTombstones) {
      final row = _object(raw, const {'libraryId', 'playlistId'});
      final libraryId = _string(row['libraryId'], maximum: 32);
      final playlistId = _integer(row['playlistId'], minimum: 1);
      if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(libraryId) ||
          !playlistTombstoneKeys.add((libraryId, playlistId))) {
        _invalid();
      }
      playlistTombstones.add(
        BackupPlaylistOriginTombstone(
          libraryId: libraryId,
          playlistId: playlistId,
        ),
      );
    }
    final itemKeys = <(int, String)>{};
    final items = <BackupPlaylistItemRecord>[];
    for (final raw in rawItems) {
      final row = _object(raw, const {'playlistId', 'trackId', 'position'});
      final playlistId = _integer(row['playlistId'], minimum: 1);
      final trackId = _identity(row['trackId']);
      if (!playlistIds.contains(playlistId) ||
          !trackIds.contains(trackId) ||
          !itemKeys.add((playlistId, trackId))) {
        _invalid();
      }
      items.add(
        BackupPlaylistItemRecord(
          playlistId: playlistId,
          trackId: trackId,
          position: _integer(row['position']),
        ),
      );
    }
    final historyIds = <String>{};
    final history = <BackupHistoryRecord>[];
    for (final raw in rawHistory) {
      final row = _object(raw, const {
        'trackId',
        'lastPositionMs',
        'playCount',
        'lastPlayedAtMillis',
      });
      final id = _identity(row['trackId']);
      if (!trackIds.contains(id) || !historyIds.add(id)) _invalid();
      history.add(
        BackupHistoryRecord(
          trackId: id,
          lastPositionMs: _integer(row['lastPositionMs']),
          playCount: _integer(row['playCount']),
          lastPlayedAtMillis: _integer(row['lastPlayedAtMillis']),
        ),
      );
    }
    final reservations = <String>{};
    for (final raw in rawReservations) {
      if (!reservations.add(_identity(raw))) _invalid();
    }
    final restoredReservations = <RestoredTrackOrigin>[];
    final restoredKeys = <(String, String)>{};
    for (final raw in rawRestoredReservations) {
      final origin = RestoredTrackOrigin.fromJson(raw);
      if (origin.sourceType != MusicSourceType.local ||
          !origin.wasLocalIdentityPinned ||
          !restoredKeys.add((origin.libraryId, origin.trackId))) {
        _invalid();
      }
      restoredReservations.add(origin);
    }
    final roots = object['localRoots'];
    final metadataOverrides = <BackupMetadataOverrideRecord>[];
    final overrideIds = <String>{};
    final sourceById = {
      for (final record in tracks) record.track.id: record.track,
    };
    if (archiveVersion >= 4) {
      for (final raw in _list(
        object['metadataOverrides'],
        maximum: maxTracks,
      )) {
        final record = _object(raw, const {
          'trackId',
          'value',
          'updatedAtMillis',
        });
        final id = _identity(record['trackId']);
        final value = TrackMetadataOverride.fromJson(record['value']);
        final updated = _integer(record['updatedAtMillis']);
        if (!overrideIds.add(id) ||
            sourceById[id] == null ||
            !value.matches(sourceById[id]!) ||
            updated < 0) {
          _invalid();
        }
        metadataOverrides.add(
          BackupMetadataOverrideRecord(
            trackId: id,
            value: value,
            updatedAtMillis: updated,
          ),
        );
      }
    }
    return MusicDatabaseBackupSnapshot(
      catalogRevision: _integer(object['catalogRevision'], minimum: 0),
      localRevision: _integer(object['localRevision'], minimum: 0),
      tracks: tracks,
      metadataOverrides: metadataOverrides,
      favorites: favorites,
      playlists: playlists,
      playlistItems: items,
      history: history,
      localRoots: roots == null
          ? null
          : [for (final raw in _list(roots, maximum: maxRoots)) _string(raw)],
      reservedIdentityIds: reservations,
      restoredIdentityReservations: restoredReservations,
      restoredPlaylistTombstones: playlistTombstones,
      trackReferences: references,
    );
  }

  static Map<String, Object?> _writeTrack(BackupTrackRecord record) {
    final track = record.track;
    return {
      'id': track.id,
      'sourceId': track.sourceId,
      'sourceType': track.sourceType.name,
      'title': track.title,
      'artist': track.artist,
      'album': track.album,
      'durationMicroseconds': track.duration?.inMicroseconds,
      'artwork': track.artwork?.toString(),
      'albumArtist': track.albumArtist,
      'genre': track.genre,
      'year': track.year,
      'trackNumber': track.trackNumber,
      'discNumber': track.discNumber,
      'fileName': track.fileName,
      'extension': track.extension,
      'fileSize': track.fileSize,
      'sha1': track.sha1,
      'pickCode': track.pickCode,
      'parentId': track.parentId,
      'filePath': track.filePath,
      'modifiedAt': track.modifiedAt,
      'fileModifiedMicros': track.fileModifiedMicros,
      'bitrate': track.bitrate,
      'sampleRate': track.sampleRate,
      'channels': track.channels,
      'lyrics': track.lyrics,
      'coverPath': track.coverPath,
      'metadataLoaded': track.metadataLoaded,
      'isTemporary': track.isTemporary,
      'localIdentityPinned': track.localIdentityPinned,
      'restoredFrom': track.restoredFrom?.toJson(),
      'updatedAtMillis': record.updatedAtMillis,
    };
  }

  static BackupTrackRecord _readTrack(
    Object? value, {
    required int archiveVersion,
  }) {
    final object = _object(value, {
      'id',
      'sourceId',
      'sourceType',
      'title',
      'artist',
      'album',
      'durationMicroseconds',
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
      if (archiveVersion >= 2) 'restoredFrom',
      'updatedAtMillis',
    });
    final artworkText = object['artwork'];
    Uri? artwork;
    if (artworkText != null) {
      final text = _string(artworkText);
      artwork = Uri.tryParse(text);
      if (artwork == null || artwork.toString() != text) _invalid();
    }
    final durationValue = object['durationMicroseconds'];
    final sourceType = _enum(object['sourceType'], MusicSourceType.values);
    final restoredFrom = object['restoredFrom'] == null
        ? null
        : RestoredTrackOrigin.fromJson(object['restoredFrom']);
    final id = _identity(object['id']);
    final localIdentityPinned = _boolean(object['localIdentityPinned']);
    if (localIdentityPinned && sourceType != MusicSourceType.local) _invalid();
    if ((sourceType == MusicSourceType.unresolved) != (restoredFrom != null) ||
        (archiveVersion == 1 && sourceType == MusicSourceType.unresolved)) {
      _invalid();
    }
    if (restoredFrom != null &&
        (localIdentityPinned ||
            id !=
                backupRestoredTrackId(
                  restoredFrom.libraryId,
                  restoredFrom.trackId,
                ))) {
      _invalid();
    }
    return BackupTrackRecord(
      track: MusicTrack(
        id: id,
        sourceId: _string(object['sourceId']),
        sourceType: sourceType,
        title: _string(object['title']),
        artist: _string(object['artist']),
        album: _string(object['album']),
        duration: durationValue == null ? null : _duration(durationValue),
        artwork: artwork,
        albumArtist: _string(object['albumArtist']),
        genre: _string(object['genre']),
        year: _integer(object['year']),
        trackNumber: _integer(object['trackNumber']),
        discNumber: _integer(object['discNumber']),
        fileName: _string(object['fileName']),
        extension: _string(object['extension']),
        fileSize: _integer(object['fileSize']),
        sha1: _string(object['sha1']),
        pickCode: _string(object['pickCode']),
        parentId: _string(object['parentId']),
        filePath: _string(object['filePath']),
        modifiedAt: _integer(object['modifiedAt']),
        fileModifiedMicros: _integer(object['fileModifiedMicros']),
        bitrate: _integer(object['bitrate']),
        sampleRate: _integer(object['sampleRate']),
        channels: _integer(object['channels']),
        lyrics: _string(object['lyrics']),
        coverPath: _string(object['coverPath']),
        metadataLoaded: _boolean(object['metadataLoaded']),
        isTemporary: _boolean(object['isTemporary']),
        localIdentityPinned: localIdentityPinned,
        restoredFrom: restoredFrom,
      ),
      updatedAtMillis: _integer(object['updatedAtMillis']),
    );
  }

  static Map<String, Object?> _writePreferences(
    AppPreferencesSnapshot preferences,
  ) => {
    'themeMode': preferences.themeMode.name,
    'volume': preferences.volume,
    'muted': preferences.muted,
    'playbackMode': preferences.playbackMode,
    'playbackRate': preferences.playbackRate,
    'equalizer': {
      'enabled': preferences.equalizer.enabled,
      'preampDb': preferences.equalizer.preampDb,
      'gains': preferences.equalizer.gains,
    },
    'replayGain': {
      'mode': preferences.replayGain.mode.name,
      'preampDb': preferences.replayGain.preampDb,
      'fallbackDb': preferences.replayGain.fallbackDb,
      'preventClipping': preferences.replayGain.preventClipping,
    },
    'crossfade': {
      'enabled': preferences.crossfade.enabled,
      'durationMicroseconds': preferences.crossfade.duration.inMicroseconds,
    },
    'lyricOffsetsMs': preferences.lyricOffsetsMs,
    'playbackSession': _writeSession(preferences.playbackSession),
  };

  static AppPreferencesSnapshot _readPreferences(Object? value) {
    final object = _object(value, const {
      'themeMode',
      'volume',
      'muted',
      'playbackMode',
      'playbackRate',
      'equalizer',
      'replayGain',
      'crossfade',
      'lyricOffsetsMs',
      'playbackSession',
    });
    final playbackMode = _string(object['playbackMode']);
    if (!const {
      'sequence',
      'repeatAll',
      'repeatOne',
      'shuffle',
      'shuffleOnce',
      'shuffleRepeatOne',
    }.contains(playbackMode)) {
      _invalid();
    }
    final eq = _object(object['equalizer'], const {
      'enabled',
      'preampDb',
      'gains',
    });
    final gains = _list(eq['gains'], maximum: 10);
    if (gains.length != 10) _invalid();
    final gain = _object(object['replayGain'], const {
      'mode',
      'preampDb',
      'fallbackDb',
      'preventClipping',
    });
    final crossfade = _object(object['crossfade'], const {
      'enabled',
      'durationMicroseconds',
    });
    final offsets = object['lyricOffsetsMs'];
    if (offsets is! Map<String, Object?>) _invalid();
    if (offsets.length > 2000) _tooLarge();
    final lyricOffsets = <String, int>{};
    for (final entry in offsets.entries) {
      lyricOffsets[_identity(entry.key)] = _integer(
        entry.value,
        minimum: -30000,
        maximum: 30000,
      );
    }
    final offsetBytes = utf8.encode(jsonEncode(lyricOffsets));
    if (offsetBytes.length > 512 * 1024) _tooLarge();
    return AppPreferencesSnapshot(
      themeMode: _enum(object['themeMode'], ThemeMode.values),
      volume: _number(object['volume'], minimum: 0, maximum: 1),
      muted: _boolean(object['muted']),
      playbackMode: playbackMode,
      playbackRate: _number(
        object['playbackRate'],
        minimum: PlaybackRates.minimum,
        maximum: PlaybackRates.maximum,
      ),
      equalizer: EqualizerSettings(
        enabled: _boolean(eq['enabled']),
        preampDb: _number(eq['preampDb'], minimum: -12, maximum: 0),
        gains: [
          for (final value in gains) _number(value, minimum: -12, maximum: 12),
        ],
      ),
      replayGain: ReplayGainSettings(
        mode: _enum(gain['mode'], ReplayGainMode.values),
        preampDb: _number(gain['preampDb'], minimum: -12, maximum: 12),
        fallbackDb: _number(gain['fallbackDb'], minimum: -12, maximum: 0),
        preventClipping: _boolean(gain['preventClipping']),
      ),
      crossfade: CrossfadeSettings(
        enabled: _boolean(crossfade['enabled']),
        duration: _duration(
          crossfade['durationMicroseconds'],
          minimum: 1,
          maximum: 12000000,
        ),
      ),
      lyricOffsetsMs: lyricOffsets,
      playbackSession: _readSession(object['playbackSession']),
    );
  }

  static Map<String, Object?>? _writeSession(
    PlaybackSessionSnapshot? session,
  ) => session == null
      ? null
      : {
          'queueIds': session.queueIds,
          'currentIndex': session.currentIndex,
          'positionMicroseconds': session.position.inMicroseconds,
          'nextUpIds': session.nextUpIds,
          'shuffle': session.shuffle == null
              ? null
              : {
                  'historyIds': session.shuffle!.historyIds,
                  'cursor': session.shuffle!.cursor,
                  'remainingIds': session.shuffle!.remainingIds,
                },
        };

  static PlaybackSessionSnapshot? _readSession(Object? value) {
    if (value == null) return null;
    final object = _object(value, const {
      'queueIds',
      'currentIndex',
      'positionMicroseconds',
      'nextUpIds',
      'shuffle',
    });
    final queue = [
      for (final id in _list(object['queueIds'], maximum: 10000)) _identity(id),
    ];
    if (queue.isEmpty) _invalid();
    final index = _integer(
      object['currentIndex'],
      minimum: 0,
      maximum: queue.length - 1,
    );
    final known = queue.toSet();
    List<String> readKnownIds(Object? raw, {bool unique = false}) {
      final result = <String>[];
      final seen = <String>{};
      for (final value in _list(
        raw,
        maximum: PlaybackShuffleSnapshot.maxHistory,
      )) {
        final id = _identity(value);
        if (!known.contains(id) || (unique && !seen.add(id))) _invalid();
        result.add(id);
      }
      return result;
    }

    final nextUp = readKnownIds(object['nextUpIds'], unique: true);
    PlaybackShuffleSnapshot? shuffle;
    if (object['shuffle'] != null) {
      final raw = _object(object['shuffle'], const {
        'historyIds',
        'cursor',
        'remainingIds',
      });
      final history = readKnownIds(raw['historyIds']);
      if (history.isEmpty) _invalid();
      final cursor = _integer(
        raw['cursor'],
        minimum: 0,
        maximum: history.length - 1,
      );
      final remaining = readKnownIds(raw['remainingIds'], unique: true);
      if (history[cursor] != queue[index] || remaining.contains(queue[index])) {
        _invalid();
      }
      shuffle = PlaybackShuffleSnapshot(
        historyIds: history,
        cursor: cursor,
        remainingIds: remaining,
      );
    }
    return PlaybackSessionSnapshot(
      queueIds: queue,
      currentIndex: index,
      position: _duration(
        object['positionMicroseconds'],
        maximum: 31536000000000,
      ),
      nextUpIds: nextUp,
      shuffle: shuffle,
    );
  }

  static Object? _parseJson(
    String text, {
    int maxStringLength = maxStringCodeUnits,
  }) {
    _JsonGuard(text, maxStringLength: maxStringLength).check();
    return jsonDecode(text);
  }

  static Map<String, Object?> _object(Object? value, Set<String> fields) {
    if (value is! Map<String, Object?> ||
        value.length != fields.length ||
        !value.keys.every(fields.contains)) {
      _invalid();
    }
    return value;
  }

  static List<Object?> _list(Object? value, {int maximum = maxCollectionRows}) {
    if (value is! List<Object?>) _invalid();
    if (value.length > maximum) _tooLarge();
    return value;
  }

  static String _identity(Object? value) {
    final result = _string(value, maximum: maxIdentityCodeUnits);
    if (result.isEmpty) _invalid();
    return result;
  }

  static String _string(Object? value, {int maximum = maxStringCodeUnits}) {
    if (value is! String) _invalid();
    if (value.length > maximum) _tooLarge();
    // UTF-8 encoding replaces unpaired UTF-16 surrogates. Reject them so an
    // otherwise successful export can never silently change stored text.
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (++i >= value.length) _invalid();
        final next = value.codeUnitAt(i);
        if (next < 0xdc00 || next > 0xdfff) _invalid();
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        _invalid();
      }
    }
    return value;
  }

  static int _integer(
    Object? value, {
    int minimum = -9223372036854775808,
    int maximum = 9223372036854775807,
  }) {
    if (value is! int || value < minimum || value > maximum) _invalid();
    return value;
  }

  static double _number(
    Object? value, {
    required double minimum,
    required double maximum,
  }) {
    if (value is! num ||
        !value.isFinite ||
        value < minimum ||
        value > maximum) {
      _invalid();
    }
    return value.toDouble();
  }

  static bool _boolean(Object? value) {
    if (value is! bool) _invalid();
    return value;
  }

  static T _enum<T extends Enum>(Object? value, List<T> values) {
    for (final item in values) {
      if (item.name == value) return item;
    }
    _invalid();
  }

  static Duration _duration(
    Object? value, {
    int minimum = 0,
    int maximum = 9223372036854775807,
  }) {
    final micros = _integer(value, minimum: minimum, maximum: maximum);
    final result = Duration(microseconds: micros);
    if (result.inMicroseconds != micros) _invalid();
    return result;
  }

  static Never _invalid() =>
      throw const BackupArchiveException(BackupArchiveFailure.invalid);

  static Never _tooLarge() =>
      throw const BackupArchiveException(BackupArchiveFailure.tooLarge);
}

final class _BoundedByteSink implements Sink<List<int>> {
  _BoundedByteSink(this.maximumBytes);

  final int maximumBytes;
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (bytes.length + data.length > maximumBytes) {
      BackupArchiveCodec._tooLarge();
    }
    bytes.add(data);
  }

  @override
  void close() {}
}

/// A non-recursive-allocation preflight for untrusted JSON. Only nesting uses
/// the call stack (bounded before descent); duplicate keys are compared after
/// JSON unescaping, so `name` and `\u006eame` cannot shadow each other.
final class _JsonGuard {
  _JsonGuard(this.text, {required this.maxStringLength});

  final String text;
  final int maxStringLength;
  var _offset = 0;
  var _values = 0;

  void check() {
    _value(0);
    _whitespace();
    if (_offset != text.length) BackupArchiveCodec._invalid();
  }

  void _value(int depth) {
    _whitespace();
    if (depth > BackupArchiveCodec.maxJsonDepth || ++_values > 5000000) {
      BackupArchiveCodec._tooLarge();
    }
    if (_offset >= text.length) BackupArchiveCodec._invalid();
    switch (text.codeUnitAt(_offset)) {
      case 0x7b: // {
        _offset++;
        _whitespace();
        final keys = <String>{};
        if (_take(0x7d)) return;
        while (true) {
          _whitespace();
          final start = _offset;
          _string();
          final key = jsonDecode(text.substring(start, _offset)) as String;
          if (!keys.add(key)) BackupArchiveCodec._invalid();
          _whitespace();
          if (!_take(0x3a)) BackupArchiveCodec._invalid(); // :
          _value(depth + 1);
          _whitespace();
          if (_take(0x7d)) return; // }
          if (!_take(0x2c)) BackupArchiveCodec._invalid(); // ,
        }
      case 0x5b: // [
        _offset++;
        _whitespace();
        if (_take(0x5d)) return;
        while (true) {
          _value(depth + 1);
          _whitespace();
          if (_take(0x5d)) return;
          if (!_take(0x2c)) BackupArchiveCodec._invalid();
        }
      case 0x22:
        _string();
      default:
        // The Dart decoder validates literal and number grammar. Consume one
        // bounded token here only to locate its structural end safely.
        final start = _offset;
        while (_offset < text.length) {
          final unit = text.codeUnitAt(_offset);
          if (unit == 0x2c ||
              unit == 0x7d ||
              unit == 0x5d ||
              _isWhitespace(unit)) {
            break;
          }
          _offset++;
        }
        if (_offset == start) BackupArchiveCodec._invalid();
        if (_offset - start > 128) BackupArchiveCodec._invalid();
    }
  }

  void _string() {
    if (!_take(0x22)) BackupArchiveCodec._invalid();
    final start = _offset;
    var decodedLength = 0;
    while (_offset < text.length) {
      final unit = text.codeUnitAt(_offset++);
      if (unit == 0x22) return;
      if (unit < 0x20) BackupArchiveCodec._invalid();
      if (unit == 0x5c) {
        if (_offset >= text.length) BackupArchiveCodec._invalid();
        final escape = text.codeUnitAt(_offset++);
        if (escape == 0x75) {
          if (_offset + 4 > text.length) BackupArchiveCodec._invalid();
          for (var i = 0; i < 4; i++) {
            final hex = text.codeUnitAt(_offset++);
            if (!((hex >= 0x30 && hex <= 0x39) ||
                (hex >= 0x61 && hex <= 0x66) ||
                (hex >= 0x41 && hex <= 0x46))) {
              BackupArchiveCodec._invalid();
            }
          }
        } else if (!const {
          0x22,
          0x5c,
          0x2f,
          0x62,
          0x66,
          0x6e,
          0x72,
          0x74,
        }.contains(escape)) {
          BackupArchiveCodec._invalid();
        }
      }
      if (++decodedLength > maxStringLength ||
          _offset - start > BackupArchiveCodec.maxArchiveBytes) {
        BackupArchiveCodec._tooLarge();
      }
    }
    BackupArchiveCodec._invalid();
  }

  bool _take(int unit) {
    if (_offset >= text.length || text.codeUnitAt(_offset) != unit) {
      return false;
    }
    _offset++;
    return true;
  }

  void _whitespace() {
    while (_offset < text.length && _isWhitespace(text.codeUnitAt(_offset))) {
      _offset++;
    }
  }

  static bool _isWhitespace(int unit) =>
      unit == 0x20 || unit == 0x09 || unit == 0x0a || unit == 0x0d;
}
