import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'music_track.dart';

/// Immutable browsing projections of an already merged library snapshot.
///
/// This layer only removes repeated IDs (first occurrence wins). Distinct
/// local, cloud and offline identities remain distinct even for equal content.
final class LibraryCollections {
  LibraryCollections._(
    List<AlbumCollection> albums,
    List<ArtistCollection> artists,
  ) : albums = List.unmodifiable(albums),
      artists = List.unmodifiable(artists),
      _albumsById = Map.unmodifiable({
        for (final album in albums) album.id: album,
      }),
      _artistsById = Map.unmodifiable({
        for (final artist in artists) artist.id: artist,
      });

  factory LibraryCollections.fromTracks(Iterable<MusicTrack> input) {
    final byId = <String, MusicTrack>{};
    for (final track in input) {
      byId.putIfAbsent(track.id, () => track);
    }
    final tracks = byId.values.toList()..sort(_compareTracks);
    final albumBuilders = <String, _AlbumBuilder>{};
    final artistBuilders = <String, _ArtistBuilder>{};
    final trackAlbums = <String, String>{};

    for (final track in tracks) {
      final performer = _artistIdentity(track.artist);
      final owner = _artistIdentity(
        _isKnownArtist(track.albumArtist) ? track.albumArtist : track.artist,
      );
      final unknownAlbum = _unknownAlbums.contains(_normalize(track.album));
      final folder = unknownAlbum ? _folderScope(track) : null;
      final albumId = _stableId('album', [
        if (unknownAlbum) 'unknown' else 'named',
        owner.id,
        if (unknownAlbum) ...folder!.key else _normalize(track.album),
      ]);
      final album = albumBuilders.putIfAbsent(
        albumId,
        () => _AlbumBuilder(
          id: albumId,
          title: unknownAlbum ? '未知专辑' : _displayText(track.album),
          owner: owner,
          isUnknownAlbum: unknownAlbum,
          folderLabel: folder?.label,
        ),
      );
      album.tracks.add(track);
      trackAlbums[track.id] = albumId;

      // Album artists own compilations, while each unmodified performer credit
      // remains discoverable. A group name or a guest credit is never split.
      for (final identity in {
        owner.id: owner,
        performer.id: performer,
      }.values) {
        final artist = artistBuilders.putIfAbsent(
          identity.id,
          () => _ArtistBuilder(identity),
        );
        artist.trackIds.add(track.id);
        artist.albumIds.add(albumId);
      }
    }

    final albums = [
      for (final builder in albumBuilders.values)
        AlbumCollection._(
          id: builder.id,
          title: builder.title,
          artistName: builder.owner.name,
          artistId: builder.owner.id,
          isUnknownAlbum: builder.isUnknownAlbum,
          folderLabel: builder.folderLabel,
          tracks: builder.tracks,
        ),
    ]..sort(_compareAlbums);
    final albumById = {for (final album in albums) album.id: album};
    final albumOrder = {
      for (var index = 0; index < albums.length; index++)
        albums[index].id: index,
    };
    final artists =
        [
          for (final builder in artistBuilders.values)
            ArtistCollection._(
              id: builder.identity.id,
              name: builder.identity.name,
              isUnknownArtist: builder.identity.isUnknown,
              albums: [
                for (final id in builder.albumIds) albumById[id]!,
              ]..sort((a, b) => albumOrder[a.id]!.compareTo(albumOrder[b.id]!)),
              tracks: [for (final id in builder.trackIds) byId[id]!]
                ..sort((a, b) {
                  final album = albumOrder[trackAlbums[a.id]]!.compareTo(
                    albumOrder[trackAlbums[b.id]]!,
                  );
                  return album != 0 ? album : _compareTracks(a, b);
                }),
            ),
        ]..sort((a, b) {
          final name = _normalize(a.name).compareTo(_normalize(b.name));
          return name != 0 ? name : a.id.compareTo(b.id);
        });
    return LibraryCollections._(albums, artists);
  }

  final List<AlbumCollection> albums;
  final List<ArtistCollection> artists;
  final Map<String, AlbumCollection> _albumsById;
  final Map<String, ArtistCollection> _artistsById;

  bool get isEmpty => albums.isEmpty;
  AlbumCollection? albumById(String id) => _albumsById[id];
  ArtistCollection? artistById(String id) => _artistsById[id];
}

final class AlbumCollection {
  AlbumCollection._({
    required this.id,
    required this.title,
    required this.artistName,
    required this.artistId,
    required this.isUnknownAlbum,
    required this.folderLabel,
    required List<MusicTrack> tracks,
  }) : tracks = List.unmodifiable(tracks),
       totalDuration = _totalDuration(tracks),
       hasUnknownDuration = tracks.any(_hasUnknownDuration),
       artworkTrack = _artworkTrack(tracks);

  final String id;
  final String title;
  final String artistName;
  final String artistId;
  final bool isUnknownAlbum;

  /// A display hint for unknown-album groups, never an identifier or file path.
  final String? folderLabel;
  final List<MusicTrack> tracks;

  /// Sum of known positive durations; incomplete if [hasUnknownDuration].
  final Duration totalDuration;
  final bool hasUnknownDuration;

  /// A metadata-only candidate for the existing TrackArtwork widget. No IO is
  /// performed here; the widget retains responsibility for image failures.
  final MusicTrack artworkTrack;
  int get trackCount => tracks.length;
  Uri? get artwork => artworkTrack.artwork;
  String get coverPath => artworkTrack.coverPath;
}

final class ArtistCollection {
  ArtistCollection._({
    required this.id,
    required this.name,
    required this.isUnknownArtist,
    required List<AlbumCollection> albums,
    required List<MusicTrack> tracks,
  }) : albums = List.unmodifiable(albums),
       tracks = List.unmodifiable(tracks),
       totalDuration = _totalDuration(tracks),
       hasUnknownDuration = tracks.any(_hasUnknownDuration),
       artworkTrack = _artworkTrack(tracks);

  final String id;
  final String name;
  final bool isUnknownArtist;

  /// Whole albums containing this artist, including compilation collaborators.
  final List<AlbumCollection> albums;

  /// Only this artist's tracks, ordered by album and then by disc/track number.
  final List<MusicTrack> tracks;
  final Duration totalDuration;
  final bool hasUnknownDuration;
  final MusicTrack artworkTrack;
  int get albumCount => albums.length;
  int get trackCount => tracks.length;
  Uri? get artwork => artworkTrack.artwork;
  String get coverPath => artworkTrack.coverPath;
}

// Keep the same whitespace/case and unknown-label conventions as LibraryMerge.
final _whitespace = RegExp(r'\s+');
const _unknownArtists = {
  '',
  'unknown',
  'unknown artist',
  '<unknown>',
  '未知',
  '未知艺术家',
  '未知歌手',
};
const _unknownAlbums = {
  '',
  'unknown',
  'unknown album',
  '<unknown>',
  '未知',
  '未知专辑',
};
String _normalize(String value) => _displayText(value).toLowerCase();
String _displayText(String value) => value.trim().replaceAll(_whitespace, ' ');
bool _isKnownArtist(String value) =>
    !_unknownArtists.contains(_normalize(value));

String _stableId(String kind, List<String> key) =>
    '$kind:${sha256.convert(utf8.encode(jsonEncode(key)))}';

_ArtistIdentity _artistIdentity(String value) {
  final known = _isKnownArtist(value);
  return _ArtistIdentity(
    id: _stableId('artist', known ? ['named', _normalize(value)] : ['unknown']),
    name: known ? _displayText(value) : '未知艺术家',
    isUnknown: !known,
  );
}

int _compareTracks(MusicTrack a, MusicTrack b) {
  var comparison = (a.discNumber > 0 ? a.discNumber : 1).compareTo(
    b.discNumber > 0 ? b.discNumber : 1,
  );
  if (comparison != 0) return comparison;
  final aKnown = a.trackNumber > 0;
  final bKnown = b.trackNumber > 0;
  if (aKnown != bKnown) return aKnown ? -1 : 1;
  if (aKnown) {
    comparison = a.trackNumber.compareTo(b.trackNumber);
    if (comparison != 0) return comparison;
  }
  comparison = _normalize(a.displayTitle).compareTo(_normalize(b.displayTitle));
  return comparison != 0 ? comparison : a.id.compareTo(b.id);
}

int _compareAlbums(AlbumCollection a, AlbumCollection b) {
  var comparison = _normalize(a.title).compareTo(_normalize(b.title));
  if (comparison != 0) return comparison;
  comparison = _normalize(a.artistName).compareTo(_normalize(b.artistName));
  if (comparison != 0) return comparison;
  comparison = (a.folderLabel ?? '').compareTo(b.folderLabel ?? '');
  return comparison != 0 ? comparison : a.id.compareTo(b.id);
}

bool _hasUnknownDuration(MusicTrack track) =>
    track.duration == null || track.duration! <= Duration.zero;
Duration _totalDuration(List<MusicTrack> tracks) => Duration(
  microseconds: tracks.fold(
    0,
    (total, track) =>
        total +
        (_hasUnknownDuration(track) ? 0 : track.duration!.inMicroseconds),
  ),
);

MusicTrack _artworkTrack(List<MusicTrack> tracks) => tracks.firstWhere(
  (track) => track.coverPath.isNotEmpty,
  orElse: () => tracks.firstWhere(
    (track) =>
        track.artwork?.isScheme('http') == true ||
        track.artwork?.isScheme('https') == true,
    orElse: () => tracks.first,
  ),
);

_FolderScope _folderScope(MusicTrack track) {
  final path = track.filePath;
  final fallback = _FolderScope([
    'track',
    track.id,
  ], track.fileName.trim().isEmpty ? track.displayTitle : track.fileName);
  // A cache directory has no relationship to the original album's folder.
  if (track.isOffline) return fallback;
  if (track.isCloud) {
    final parent = track.parentId.trim();
    final folder = path.startsWith('/')
        ? p.posix.dirname(p.posix.normalize(path))
        : null;
    final label = folder == null ? '115 目录' : _pathLabel(folder, p.posix);
    if (parent.isNotEmpty) return _FolderScope(['115-parent', parent], label);
    if (folder != null) return _FolderScope(['115-path', folder], label);
    return fallback;
  }
  final pathUri = Uri.tryParse(path);
  if (pathUri?.isScheme('content') == true) {
    // AndroidSafLibrary stores the parentUri explicitly returned by the native
    // scanner. Document IDs are opaque: only an explicit parent document URI
    // establishes a folder; the file URI/tree grant cannot imply one.
    final parent = Uri.tryParse(track.parentId.trim());
    if (parent == null ||
        !parent.isScheme('content') ||
        parent.authority.isEmpty ||
        parent.authority != pathUri!.authority ||
        parent.hasQuery ||
        parent.hasFragment) {
      return fallback;
    }
    final segments = parent.pathSegments;
    final String documentId;
    if (segments.length == 2 && segments[0] == 'document') {
      documentId = segments[1];
    } else if (segments.length == 4 &&
        segments[0] == 'tree' &&
        segments[1].isNotEmpty &&
        segments[2] == 'document') {
      documentId = segments[3];
    } else {
      return fallback;
    }
    if (documentId.isEmpty) return fallback;
    return _FolderScope([
      'saf-parent',
      parent.authority,
      documentId,
    ], documentId.contains('/') ? p.posix.basename(documentId) : '授权目录');
  }
  if (path.trim().isEmpty) return fallback;
  var localPath = path;
  var windows =
      RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) || path.startsWith(r'\\');
  final uri = pathUri;
  if (uri?.scheme == 'file') {
    windows =
        uri!.host.isNotEmpty || RegExp(r'^/[a-zA-Z]:/').hasMatch(uri.path);
    try {
      localPath = uri.toFilePath(windows: windows);
    } on UnsupportedError {
      return fallback;
    } on FormatException {
      return fallback;
    }
  } else if (!windows && uri != null && uri.hasScheme) {
    return fallback;
  }
  final context = windows ? p.windows : p.posix;
  // A relative path depends on the process working directory and is not a
  // reliable identity for a saved album collection.
  if (!context.isAbsolute(localPath)) return fallback;
  final folder = context.dirname(context.normalize(localPath));
  if (folder == '.') return fallback;
  return _FolderScope([
    'local-folder',
    windows ? folder.toLowerCase() : folder,
  ], _pathLabel(folder, context));
}

String _pathLabel(String folder, p.Context context) {
  final basename = context.basename(folder);
  return basename.isEmpty || basename == context.separator ? '根目录' : basename;
}

final class _ArtistIdentity {
  const _ArtistIdentity({
    required this.id,
    required this.name,
    required this.isUnknown,
  });
  final String id;
  final String name;
  final bool isUnknown;
}

final class _FolderScope {
  const _FolderScope(this.key, this.label);
  final List<String> key;
  final String label;
}

final class _AlbumBuilder {
  _AlbumBuilder({
    required this.id,
    required this.title,
    required this.owner,
    required this.isUnknownAlbum,
    required this.folderLabel,
  });
  final String id;
  final String title;
  final _ArtistIdentity owner;
  final bool isUnknownAlbum;
  final String? folderLabel;
  final tracks = <MusicTrack>[];
}

final class _ArtistBuilder {
  _ArtistBuilder(this.identity);
  final _ArtistIdentity identity;
  final trackIds = <String>{};
  final albumIds = <String>{};
}
