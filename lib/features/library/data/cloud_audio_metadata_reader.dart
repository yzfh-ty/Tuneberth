import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../../core/network/bounded_range_reader.dart';
import '../../playback/domain/playback_source.dart';
import '../domain/music_track.dart';
import 'cloud_metadata_snapshot.dart';

/// Best-effort cloud tag enrichment. Only bounded metadata ranges are fetched.
///
/// Successful cache entries expire after 30 days; misses retry after 10 minutes.
/// Account scope + file ID + SHA-1/mtime/size + parser version identify entries.
/// JSON contains only parsed tags and a content-addressed local cover filename:
/// signed URLs, access tokens, headers and raw transport errors are never saved.
final class CloudAudioMetadataReader {
  CloudAudioMetadataReader({
    required this.cacheDirectory,
    http.Client? httpClient,
    this.successTtl = const Duration(days: 30),
    this.failureTtl = const Duration(minutes: 10),
    this.requestTimeout = const Duration(seconds: 12),
    this.maxBytes = CloudMetadataSnapshot.maxSnapshotBytes,
    DateTime Function()? now,
  }) : _client = httpClient ?? http.Client(),
       _ownsClient = httpClient == null,
       _now = now ?? DateTime.now;

  final Directory cacheDirectory;
  final http.Client _client;
  final bool _ownsClient;
  final Duration successTtl;
  final Duration failureTtl;
  final Duration requestTimeout;
  final int maxBytes;
  final DateTime Function() _now;
  bool _disposed = false;

  static const _cacheVersion = 1;
  static const _maxJsonBytes = 2 * 1024 * 1024;
  static const _maxTextChars = 4096;
  static const _maxLyricsChars = 512 * 1024;

  /// Shares the bounded container parser with Android SAF. This path stores
  /// only tiny temporary tag snapshots/covers, never cloud cache entries/URLs.
  Future<MusicTrack> parseLocalSnapshot(
    MusicTrack track,
    Uint8List bytes, {
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => _disposed || (isCancelled?.call() ?? false);
    if (cancelled() ||
        !track.isLocal ||
        bytes.length > CloudMetadataSnapshot.maxSnapshotBytes) {
      return track;
    }
    final parsed = await _parse(bytes, track.extension);
    if (cancelled()) return track;
    final coverPath = await _writeCover(parsed);
    if (cancelled()) return track;
    final result = _apply(track, parsed, coverPath);
    return result.copyWith(
      albumArtist: parsed.albumArtist.isEmpty
          ? track.albumArtist
          : parsed.albumArtist,
      genre: parsed.genre.isEmpty ? track.genre : parsed.genre,
      year: parsed.year == 0 ? track.year : parsed.year,
      trackNumber: parsed.trackNumber == 0
          ? track.trackNumber
          : parsed.trackNumber,
      discNumber: parsed.discNumber == 0 ? track.discNumber : parsed.discNumber,
      bitrate: parsed.bitrate == 0 ? track.bitrate : parsed.bitrate,
      sampleRate: parsed.sampleRate == 0 ? track.sampleRate : parsed.sampleRate,
      lyrics: track.lyrics.isNotEmpty ? track.lyrics : parsed.lyrics,
      coverPath: coverPath.isEmpty ? track.coverPath : coverPath,
    );
  }

  Future<MusicTrack> enrich(
    MusicTrack track, {
    required String cacheScope,
    required Future<PlaybackSource> Function(bool forceRefresh) resolveSource,
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => _disposed || (isCancelled?.call() ?? false);
    if (cancelled() ||
        !track.isCloud ||
        cacheScope.isEmpty ||
        !CloudMetadataSnapshot.supports(track.extension)) {
      return track;
    }
    final identity = jsonEncode([
      _cacheVersion,
      cacheScope,
      track.sourceId,
      track.sha1.toLowerCase(),
      track.fileSize,
      track.modifiedAt,
    ]);
    final key = sha256.convert(utf8.encode(identity)).toString();
    try {
      final cached = await _loadCache(key);
      if (cancelled()) return track;
      if (cached != null) {
        return cached.metadata == null
            ? track
            : _apply(track, cached.metadata!, cached.coverPath);
      }
    } catch (_) {
      // Invalid/unreadable cache entries never prevent a fresh bounded read.
    }

    _ParsedMetadata? parsed;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        if (cancelled()) return track;
        final source = await resolveSource(attempt > 0);
        if (cancelled()) return track;
        final reader = BoundedRangeReader(
          client: _client,
          source: source,
          expectedSize: track.fileSize,
          maxBytes: maxBytes,
          timeout: requestTimeout,
          isCancelled: cancelled,
        );
        try {
          final snapshot = await CloudMetadataSnapshot.extract(
            reader,
            track.extension,
          );
          if (cancelled()) return track;
          parsed = await _parse(snapshot, track.extension);
          break;
        } on CloudMetadataReadException catch (error) {
          if (error.cancelled) return track;
          if (!error.expiredSource || attempt > 0) rethrow;
        }
      }
      if (parsed == null || cancelled()) return track;
      var coverPath = '';
      try {
        coverPath = await _writeCover(parsed);
        if (cancelled()) return track;
        await _saveCache(key, parsed, coverPath, cancelled);
      } catch (_) {
        // Tags remain useful if the cache disk is full or read-only.
      }
      return cancelled() ? track : _apply(track, parsed, coverPath);
    } catch (_) {
      if (!cancelled()) {
        try {
          await _saveCache(key, null, '', cancelled);
        } catch (_) {
          // Optional enrichment must not turn directory synchronization red.
        }
      }
      return track;
    }
  }

  Future<_ParsedMetadata> _parse(Uint8List bytes, String extension) async {
    await cacheDirectory.create(recursive: true);
    final working = await cacheDirectory.createTemp('metadata-probe-');
    final snapshot = File(p.join(working.path, 'tags.$extension'));
    try {
      await snapshot.writeAsBytes(bytes, flush: false);
      final path = snapshot.path;
      // File-only synchronous third-party parsing runs outside the UI isolate.
      return await Isolate.run(() => _parseSnapshot(path, extension));
    } finally {
      if (await snapshot.exists()) await snapshot.delete();
      if (await working.exists()) await working.delete();
    }
  }

  Future<String> _writeCover(_ParsedMetadata metadata) async {
    final bytes = metadata.cover;
    if (bytes == null ||
        bytes.isEmpty ||
        bytes.length > CloudMetadataSnapshot.maxCoverBytes) {
      return '';
    }
    final extension = _imageExtension(bytes);
    if (extension == null) return '';
    final directory = Directory(p.join(cacheDirectory.path, 'covers'));
    await directory.create(recursive: true);
    final digest = sha256.convert(bytes).toString();
    final output = File(p.join(directory.path, '$digest.$extension'));
    if (!await output.exists()) await output.writeAsBytes(bytes, flush: false);
    return output.path;
  }

  Future<void> _saveCache(
    String key,
    _ParsedMetadata? metadata,
    String coverPath,
    bool Function() cancelled,
  ) async {
    if (cancelled()) return;
    await cacheDirectory.create(recursive: true);
    final file = File(p.join(cacheDirectory.path, '$key.json'));
    final payload = jsonEncode({
      'version': _cacheVersion,
      'checkedAt': _now().millisecondsSinceEpoch,
      'metadata': metadata?.toJson(),
      'cover': coverPath.isEmpty ? '' : p.basename(coverPath),
    });
    if (utf8.encode(payload).length > _maxJsonBytes || cancelled()) return;
    // A cancelled older generation must not remove a newer writer's staging
    // file when the same track is requested again before cleanup completes.
    final staging = await cacheDirectory.createTemp('cache-write-');
    final temporary = File(p.join(staging.path, 'entry.json'));
    try {
      await temporary.writeAsString(payload, flush: false);
      if (!cancelled()) await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
      if (await staging.exists()) await staging.delete();
    }
  }

  Future<({_ParsedMetadata? metadata, String coverPath})?> _loadCache(
    String key,
  ) async {
    final file = File(p.join(cacheDirectory.path, '$key.json'));
    if (!await file.exists()) return null;
    final stat = await file.stat();
    if (stat.size <= 0 || stat.size > _maxJsonBytes) return null;
    final builder = BytesBuilder(copy: false);
    await for (final part in file.openRead(0, _maxJsonBytes + 1)) {
      builder.add(part);
    }
    if (builder.length > _maxJsonBytes) return null;
    final json = jsonDecode(utf8.decode(builder.takeBytes()));
    if (json is! Map<String, dynamic> || json['version'] != _cacheVersion) {
      return null;
    }
    final checkedAt = json['checkedAt'];
    if (checkedAt is! int) return null;
    final age = _now().difference(
      DateTime.fromMillisecondsSinceEpoch(checkedAt),
    );
    final rawMetadata = json['metadata'];
    if (age.isNegative ||
        age > (rawMetadata == null ? failureTtl : successTtl)) {
      return null;
    }
    if (rawMetadata == null) return (metadata: null, coverPath: '');
    if (rawMetadata is! Map<String, dynamic>) return null;
    final metadata = _ParsedMetadata.fromJson(rawMetadata);
    var coverPath = '';
    final cover = json['cover'];
    if (cover is String &&
        RegExp(r'^[a-f0-9]{64}\.(jpg|png|webp)$').hasMatch(cover)) {
      final candidate = File(p.join(cacheDirectory.path, 'covers', cover));
      if (!await candidate.exists()) return null;
      final size = await candidate.length();
      if (size > 0 && size <= CloudMetadataSnapshot.maxCoverBytes) {
        coverPath = candidate.path;
      }
    }
    return (metadata: metadata, coverPath: coverPath);
  }

  static MusicTrack _apply(
    MusicTrack track,
    _ParsedMetadata metadata,
    String coverPath,
  ) {
    return track.copyWith(
      title: metadata.title.isEmpty ? track.title : metadata.title,
      artist: metadata.artist.isEmpty ? track.artist : metadata.artist,
      album: metadata.album.isEmpty ? track.album : metadata.album,
      albumArtist: metadata.albumArtist,
      genre: metadata.genre,
      year: metadata.year,
      trackNumber: metadata.trackNumber,
      discNumber: metadata.discNumber,
      duration: metadata.durationMs > 0
          ? Duration(milliseconds: metadata.durationMs)
          : track.duration,
      bitrate: metadata.bitrate,
      sampleRate: metadata.sampleRate,
      lyrics: metadata.lyrics,
      coverPath: coverPath,
      artwork: coverPath.isNotEmpty ? Uri.file(coverPath) : track.artwork,
      metadataLoaded: true,
    );
  }

  void dispose() {
    _disposed = true;
    if (_ownsClient) _client.close();
  }

  static String? _imageExtension(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        ascii.decode(bytes.sublist(1, 4), allowInvalid: true) == 'PNG') {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xff &&
        bytes[1] == 0xd8 &&
        bytes[2] == 0xff) {
      return 'jpg';
    }
    if (bytes.length >= 12 &&
        ascii.decode(bytes.sublist(0, 4), allowInvalid: true) == 'RIFF' &&
        ascii.decode(bytes.sublist(8, 12), allowInvalid: true) == 'WEBP') {
      return 'webp';
    }
    return null;
  }
}

_ParsedMetadata _parseSnapshot(String path, String extension) {
  final raw = readMetadata(File(path), getImage: true);
  String text(
    String? value, [
    int max = CloudAudioMetadataReader._maxTextChars,
  ]) {
    final trimmed = (value ?? '').trim();
    return trimmed.length <= max ? trimmed : trimmed.substring(0, max);
  }

  int integer(int? value, int max) => (value ?? 0).clamp(0, max);
  final pictures = raw.pictures.where(
    (picture) => picture.bytes.length <= CloudMetadataSnapshot.maxCoverBytes,
  );
  return _ParsedMetadata(
    title: text(raw.title),
    artist: text(raw.artist),
    album: text(raw.album),
    albumArtist: text(raw.albumArtist),
    genre: text(raw.genres.firstOrNull),
    year: integer(raw.year?.year, 9999),
    trackNumber: integer(raw.trackNumber, 100000),
    discNumber: integer(raw.discNumber, 10000),
    // An ID3-only snapshot cannot determine the full MP3 audio duration.
    durationMs: extension.toLowerCase() == 'mp3'
        ? 0
        : integer(raw.duration?.inMilliseconds, 7 * 24 * 60 * 60 * 1000),
    bitrate: integer(raw.bitrate, 100000000),
    sampleRate: integer(raw.sampleRate, 768000),
    lyrics: text(raw.lyrics, CloudAudioMetadataReader._maxLyricsChars),
    cover: pictures.firstOrNull?.bytes,
  );
}

final class _ParsedMetadata {
  const _ParsedMetadata({
    this.title = '',
    this.artist = '',
    this.album = '',
    this.albumArtist = '',
    this.genre = '',
    this.year = 0,
    this.trackNumber = 0,
    this.discNumber = 0,
    this.durationMs = 0,
    this.bitrate = 0,
    this.sampleRate = 0,
    this.lyrics = '',
    this.cover,
  });

  final String title;
  final String artist;
  final String album;
  final String albumArtist;
  final String genre;
  final int year;
  final int trackNumber;
  final int discNumber;
  final int durationMs;
  final int bitrate;
  final int sampleRate;
  final String lyrics;
  final Uint8List? cover;

  Map<String, Object> toJson() => {
    'title': title,
    'artist': artist,
    'album': album,
    'albumArtist': albumArtist,
    'genre': genre,
    'year': year,
    'trackNumber': trackNumber,
    'discNumber': discNumber,
    'durationMs': durationMs,
    'bitrate': bitrate,
    'sampleRate': sampleRate,
    'lyrics': lyrics,
  };

  factory _ParsedMetadata.fromJson(Map<String, dynamic> json) {
    String text(
      String key, [
      int max = CloudAudioMetadataReader._maxTextChars,
    ]) {
      final value = json[key];
      if (value is! String || value.length > max) {
        throw const FormatException('invalid cached audio metadata');
      }
      return value;
    }

    int integer(String key, int max) {
      final value = json[key];
      if (value is! int || value < 0 || value > max) {
        throw const FormatException('invalid cached audio metadata');
      }
      return value;
    }

    return _ParsedMetadata(
      title: text('title'),
      artist: text('artist'),
      album: text('album'),
      albumArtist: text('albumArtist'),
      genre: text('genre'),
      year: integer('year', 9999),
      trackNumber: integer('trackNumber', 100000),
      discNumber: integer('discNumber', 10000),
      durationMs: integer('durationMs', 7 * 24 * 60 * 60 * 1000),
      bitrate: integer('bitrate', 100000000),
      sampleRate: integer('sampleRate', 768000),
      lyrics: text('lyrics', CloudAudioMetadataReader._maxLyricsChars),
    );
  }
}
