import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/owner/owner_model_codec.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _track = MusicTrack(
  id: '115:42',
  sourceId: '42',
  sourceType: MusicSourceType.cloud115,
  title: '夜航',
  artist: '歌手',
  album: '专辑',
  albumArtist: '专辑艺术家',
  genre: 'Classical',
  duration: Duration(microseconds: 123456789),
  year: 2026,
  trackNumber: 2,
  discNumber: 3,
  fileName: '夜航.flac',
  extension: 'flac',
  fileSize: 12345678901,
  sha1: '0123456789012345678901234567890123456789',
  pickCode: 'pick',
  parentId: '12',
  filePath: '/music/夜航.flac',
  modifiedAt: 1730000000,
  fileModifiedMicros: 1730000000123456,
  bitrate: 9600000,
  sampleRate: 192000,
  channels: 8,
  lyrics: '[00:01.23]夜航\n[00:02.34]归来',
  coverPath: '/cache/42.png',
  metadataLoaded: true,
  isTemporary: true,
  localIdentityPinned: false,
);

Map<String, Object?> _json(Object value) =>
    OwnerModelCodec.object(jsonDecode(jsonEncode(value)));

void main() {
  test(
    'track round trip preserves every field and sub-millisecond duration',
    () {
      final original = _track.copyWith(
        artwork: Uri.https('covers.test', '/夜航.png'),
        sourceType: MusicSourceType.local,
        localIdentityPinned: true,
      );
      final encoded = OwnerModelCodec.track(original);
      final decoded = OwnerModelCodec.readTrack(_json(encoded));
      expect(OwnerModelCodec.track(decoded), encoded);
      expect(decoded.duration!.inMicroseconds, 123456789);
      expect(decoded.fileModifiedMicros, 1730000000123456);
      expect(decoded.isTemporary, isTrue);
      expect(decoded.localIdentityPinned, isTrue);
    },
  );

  test('nullable track fields and all source types remain distinct', () {
    for (final type in MusicSourceType.values) {
      final encoded = OwnerModelCodec.track(
        _track.copyWith(
          id: type == MusicSourceType.unresolved
              ? backupRestoredTrackId(
                  '0123456789abcdef0123456789abcdef',
                  'old:42',
                )
              : null,
          sourceType: type,
          localIdentityPinned: type == MusicSourceType.local,
          restoredFrom: type == MusicSourceType.unresolved
              ? const RestoredTrackOrigin(
                  libraryId: '0123456789abcdef0123456789abcdef',
                  trackId: 'old:42',
                  sourceType: MusicSourceType.local,
                  wasLocalIdentityPinned: true,
                )
              : null,
          clearDuration: true,
          clearArtwork: true,
        ),
      );
      final decoded = OwnerModelCodec.readTrack(_json(encoded));
      expect(decoded.duration, isNull);
      expect(decoded.artwork, isNull);
      expect(decoded.sourceType, type);
      expect(decoded.needsRelink, type == MusicSourceType.unresolved);
    }
  });

  test('track restoration provenance is strict and cannot authorize media', () {
    final encoded = OwnerModelCodec.track(_track);
    const origin = RestoredTrackOrigin(
      libraryId: '0123456789abcdef0123456789abcdef',
      trackId: 'old:42',
      sourceType: MusicSourceType.local,
      wasLocalIdentityPinned: true,
    );
    for (final mutation in [
      {...encoded, 'sourceType': 'unresolved'},
      {...encoded, 'restoredFrom': origin.toJson()},
      {
        ...encoded,
        'sourceType': 'unresolved',
        'restoredFrom': {...origin.toJson(), 'extra': 'ignored?'},
      },
      {
        ...encoded,
        'sourceType': 'unresolved',
        'restoredFrom': {...origin.toJson(), 'sourceType': 'unresolved'},
      },
    ]) {
      expect(
        () => OwnerModelCodec.readTrack(mutation),
        throwsA(isA<OwnerProtocolException>()),
      );
    }
    final restored = OwnerModelCodec.readTrack({
      ...encoded,
      'id': backupRestoredTrackId(origin.libraryId, origin.trackId),
      'localIdentityPinned': false,
      'sourceType': 'unresolved',
      'restoredFrom': origin.toJson(),
    });
    expect(restored.restoredFrom, origin);
    expect(restored.isCloud, isFalse);
    expect(restored.isLocal, isFalse);
    expect(restored.isOffline, isFalse);
    for (final change in [
      {'localIdentityPinned': true},
      {'id': 'restore:forged'},
    ]) {
      expect(
        () => OwnerModelCodec.readTrack({
          ...OwnerModelCodec.track(restored),
          ...change,
        }),
        throwsA(isA<OwnerProtocolException>()),
      );
    }
  });

  test('large supported lyrics are preserved without truncation', () {
    final lyrics = '词' * OwnerModelCodec.maximumLyricsLength;
    final encoded = OwnerModelCodec.track(_track.copyWith(lyrics: lyrics));
    expect(OwnerModelCodec.readTrack(_json(encoded)).lyrics, lyrics);
  });

  test('folder round trip preserves identity, path and unicode', () {
    const folder = CloudFolder(id: '123', parentId: '0', name: '归航 / Live');
    final encoded = OwnerModelCodec.folder(folder);
    final decoded = OwnerModelCodec.readFolder(_json(encoded));
    expect(OwnerModelCodec.folder(decoded), encoded);
  });

  test('playback source preserves headers, signed URI and precise expiry', () {
    final expires = DateTime.fromMicrosecondsSinceEpoch(1796450000123456);
    final source = PlaybackSource(
      trackId: '115:42',
      uri: Uri.parse('https://media.test/a.flac?sign=abc%2Fdef&expires=123'),
      headers: {'User-Agent': 'Tuneberth/1', 'Range': 'bytes=0-'},
      expiresAt: expires,
    );
    final encoded = OwnerModelCodec.source(source);
    final decoded = OwnerModelCodec.readSource(_json(encoded));
    expect(OwnerModelCodec.source(decoded), encoded);
    expect(
      decoded.expiresAt!.microsecondsSinceEpoch,
      expires.microsecondsSinceEpoch,
    );
    expect(() => decoded.headers['new'] = 'x', throwsUnsupportedError);
  });

  test(
    'local playback transports remain supported and expiry can be absent',
    () {
      for (final uri in [
        Uri.file('/music/夜航.flac'),
        Uri.parse('content://audio/doc/42'),
        Uri.parse('fd://42'),
      ]) {
        final source = PlaybackSource(trackId: 'local:42', uri: uri);
        final decoded = OwnerModelCodec.readSource(
          _json(OwnerModelCodec.source(source)),
        );
        expect(decoded.uri, uri);
        expect(decoded.expiresAt, isNull);
      }
    },
  );

  test('track rejects missing, extra and non-string map keys', () {
    final encoded = OwnerModelCodec.track(_track);
    expect(
      () => OwnerModelCodec.readTrack({...encoded}..remove('lyrics')),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.readTrack({...encoded, 'accessToken': 'private'}),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.readTrack({42: 'wrong'}),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.readTrack(null),
      throwsA(isA<OwnerProtocolException>()),
    );
  });

  test('track rejects coercions, enum mistakes and out-of-range integers', () {
    final encoded = OwnerModelCodec.track(_track);
    for (final mutation in <String, Object?>{
      'fileSize': 1.0,
      'modifiedAt': '123',
      'fileModifiedMicros': -1,
      'durationMicros': OwnerModelCodec.maximumInteger + 1,
      'sourceType': 'unknown',
      'localIdentityPinned': true,
      'metadataLoaded': 1,
      'id': '',
    }.entries) {
      expect(
        () => OwnerModelCodec.readTrack({
          ...encoded,
          mutation.key: mutation.value,
        }),
        throwsA(isA<OwnerProtocolException>()),
        reason: mutation.key,
      );
    }
  });

  test('oversized text, lyrics and collections fail explicitly', () {
    expect(
      () => OwnerModelCodec.track(
        _track.copyWith(title: 'x' * (OwnerModelCodec.maximumTextLength + 1)),
      ),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.track(
        _track.copyWith(
          lyrics: 'x' * (OwnerModelCodec.maximumLyricsLength + 1),
        ),
      ),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.list(
        List<Object?>.filled(OwnerModelCodec.maximumCollectionLength + 1, null),
      ),
      throwsA(isA<OwnerProtocolException>()),
    );
  });

  test(
    'source rejects malformed URI, unsupported scheme and injected headers',
    () {
      final source = OwnerModelCodec.source(
        PlaybackSource(trackId: '115:42', uri: Uri.https('media.test', '/a')),
      );
      for (final uri in [
        'not a URI',
        'https://',
        'https://user:pass@media.test/a',
        'javascript:alert(1)',
        'fd://-1',
        'fd://42/extra',
      ]) {
        expect(
          () => OwnerModelCodec.readSource({...source, 'uri': uri}),
          throwsA(isA<OwnerProtocolException>()),
          reason: uri,
        );
      }
      for (final headers in [
        {'X': 'a\r\nInjected: b'},
        {'Invalid Name': 'a'},
        {'User-Agent': 'a', 'user-agent': 'b'},
        {'X': 3},
      ]) {
        expect(
          () => OwnerModelCodec.readSource({...source, 'headers': headers}),
          throwsA(isA<OwnerProtocolException>()),
        );
      }
    },
  );

  test('generic helpers reject wrong types and preserve integer precision', () {
    expect(
      OwnerModelCodec.integer({'x': OwnerModelCodec.maximumInteger}, 'x'),
      OwnerModelCodec.maximumInteger,
    );
    expect(
      () => OwnerModelCodec.integer({'x': true}, 'x'),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.text({'x': null}, 'x'),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.boolean({'x': 'false'}, 'x'),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.fields({'x': 1, 'extra': 2}, {'x'}),
      throwsA(isA<OwnerProtocolException>()),
    );
  });
}
