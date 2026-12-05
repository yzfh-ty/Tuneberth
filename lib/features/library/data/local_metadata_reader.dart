import 'dart:convert';
import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../domain/audio_file_name.dart';
import '../domain/music_track.dart';

/// Reads audio tags, embedded covers, embedded lyrics, and companion `.lrc`
/// files from local audio files.
class LocalMetadataReader {
  LocalMetadataReader({this.coverCacheDirectory});

  final Directory? coverCacheDirectory;

  static const _maxCoverBytes = 8 * 1024 * 1024;
  static const _maxLyricsChars = 512 * 1024;

  /// A sidecar can change independently of the audio file. Reuse the existing
  /// lightweight tag read for lyrics and album artist on cache hits, leaving
  /// other tags and cached artwork intact. This also repairs album artists
  /// omitted by older readers without a full scan or database migration.
  Future<MusicTrack> refreshLyrics({
    required File file,
    required MusicTrack cached,
  }) async {
    final String embeddedLyrics;
    final String albumArtist;
    try {
      final metadata = readMetadata(file, getImage: false);
      embeddedLyrics = _boundedLyrics(metadata.lyrics ?? '');
      albumArtist = (metadata.albumArtist ?? '').trim();
    } on FileSystemException {
      rethrow;
    } catch (_) {
      // Unreadable tags cannot establish whether a cached value was removed.
      return cached;
    }
    final lyrics = embeddedLyrics.isNotEmpty
        ? embeddedLyrics
        : await _readCompanionLrc(file.path);
    return lyrics == cached.lyrics && albumArtist == cached.albumArtist
        ? cached
        : cached.copyWith(lyrics: lyrics, albumArtist: albumArtist);
  }

  Future<MusicTrack> readTrack({
    required File file,
    required String stableId,
    required String sourceId,
    required int fileSize,
    required int modifiedAt,
    String sha1Digest = '',
  }) async {
    final fileName = p.basename(file.path);
    final ext = p.extension(fileName).replaceFirst('.', '').toLowerCase();
    final fallback = parseAudioFileName(fileName);

    String title = fallback.title;
    String artist = fallback.artist;
    String album = '';
    String albumArtist = '';
    String genre = '';
    int year = 0;
    int trackNumber = 0;
    int discNumber = 0;
    Duration? duration;
    int bitrate = 0;
    int sampleRate = 0;
    String lyrics = '';
    String coverPath = '';
    var metadataLoaded = false;

    try {
      final metadata = readMetadata(
        file,
        getImage: coverCacheDirectory != null,
      );
      metadataLoaded = true;
      if ((metadata.title ?? '').trim().isNotEmpty) {
        title = metadata.title!.trim();
      }
      if ((metadata.artist ?? '').trim().isNotEmpty) {
        artist = metadata.artist!.trim();
      }
      if ((metadata.album ?? '').trim().isNotEmpty) {
        album = metadata.album!.trim();
      }
      albumArtist = (metadata.albumArtist ?? '').trim();
      if (metadata.genres.isNotEmpty) {
        genre = metadata.genres.first.trim();
      }
      if (metadata.year != null) {
        year = metadata.year!.year;
      }
      trackNumber = metadata.trackNumber ?? 0;
      discNumber = metadata.discNumber ?? 0;
      if (metadata.duration != null && metadata.duration! > Duration.zero) {
        duration = metadata.duration;
      }
      bitrate = metadata.bitrate ?? 0;
      sampleRate = metadata.sampleRate ?? 0;
      if ((metadata.lyrics ?? '').trim().isNotEmpty) {
        lyrics = _boundedLyrics(metadata.lyrics!);
      }
      if (coverCacheDirectory != null && metadata.pictures.isNotEmpty) {
        final picture = metadata.pictures.first;
        if (picture.bytes.isNotEmpty &&
            picture.bytes.length <= _maxCoverBytes) {
          coverPath = await _cacheCover(
            picture.bytes,
            picture.mimetype,
            coverCacheDirectory!,
          );
        }
      }
    } on FileSystemException {
      rethrow;
    } catch (_) {
      // Keep filename-derived fallback metadata when tags are unreadable.
    }

    if (lyrics.isEmpty) {
      lyrics = await _readCompanionLrc(file.path);
    }

    return MusicTrack(
      id: stableId,
      sourceId: sourceId,
      sourceType: MusicSourceType.local,
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      genre: genre,
      year: year,
      trackNumber: trackNumber,
      discNumber: discNumber,
      duration: duration,
      artwork: coverPath.isNotEmpty ? Uri.file(coverPath) : null,
      fileName: fileName,
      extension: ext,
      fileSize: fileSize,
      sha1: sha1Digest,
      filePath: file.path,
      modifiedAt: modifiedAt,
      bitrate: bitrate,
      sampleRate: sampleRate,
      lyrics: lyrics,
      coverPath: coverPath,
      metadataLoaded: metadataLoaded,
    );
  }

  Future<String> _cacheCover(
    List<int> bytes,
    String mimeType,
    Directory cacheDir,
  ) async {
    await cacheDir.create(recursive: true);
    final hash = sha1.convert(bytes).toString();
    final ext = switch (mimeType.toLowerCase()) {
      'image/png' => '.png',
      'image/webp' => '.webp',
      _ => '.jpg',
    };
    final outFile = File(p.join(cacheDir.path, '$hash$ext'));
    if (!await outFile.exists()) {
      await outFile.writeAsBytes(bytes, flush: false);
    }
    return outFile.path;
  }

  Future<String> _readCompanionLrc(String audioPath) async {
    final lrcPath = p.setExtension(audioPath, '.lrc');
    final lrcFile = File(lrcPath);
    if (!await lrcFile.exists()) return '';
    try {
      final bytes = await lrcFile.readAsBytes();
      if (bytes.isEmpty || bytes.length > _maxLyricsChars * 2) return '';
      return _boundedLyrics(utf8.decode(bytes, allowMalformed: true));
    } on FileSystemException {
      rethrow;
    } catch (_) {
      return '';
    }
  }

  static String _boundedLyrics(String value) {
    final text = value.trim();
    return text.length > _maxLyricsChars
        ? text.substring(0, _maxLyricsChars)
        : text;
  }
}
