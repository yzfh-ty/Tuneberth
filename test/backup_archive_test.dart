import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

const _codec = BackupArchiveCodec();
const _origin = '0123456789abcdef0123456789abcdef';

MusicTrack _track(String id, MusicSourceType sourceType) => MusicTrack(
  id: id,
  sourceId: 'source:$id',
  sourceType: sourceType,
  title: '曲目 🎵 "quoted" \\ escaped\n换行',
  artist: '艺术家',
  album: '专辑',
  duration: const Duration(microseconds: 123456789),
  artwork: Uri.parse('https://art.invalid/cover?name=%E4%B8%AD'),
  albumArtist: '专辑艺术家',
  genre: 'Experimental',
  year: -1,
  trackNumber: 9,
  discNumber: 2,
  fileName: '录音.flac',
  extension: 'flac',
  fileSize: 9223372036854775807,
  sha1: 'a' * 40,
  pickCode: 'fixture-pick',
  parentId: 'parent',
  filePath: sourceType == MusicSourceType.cloud115
      ? ''
      : '/previous-device/录音.flac',
  modifiedAt: -100,
  fileModifiedMicros: -9223372036854775808,
  bitrate: -1,
  sampleRate: 96000,
  channels: 2,
  lyrics: '[00:01.00]歌词\n[00:02.00]第二句',
  coverPath: '/previous-device/cover.jpg',
  metadataLoaded: true,
  isTemporary: true,
  localIdentityPinned: true,
);

BackupArchive _archive({List<String>? roots = const ['/old/music', '']}) {
  final tracks = [
    _track('115:file', MusicSourceType.cloud115),
    _track('local:opaque', MusicSourceType.local),
    _track(
      'offline:file',
      MusicSourceType.offline,
    ).copyWith(clearArtwork: true, clearDuration: true),
  ];
  return BackupArchive(
    sourceLibraryId: _origin,
    createdAtMillis: 1796460000123,
    database: MusicDatabaseBackupSnapshot(
      catalogRevision: 99,
      localRevision: 12,
      tracks: [
        for (var i = 0; i < tracks.length; i++)
          BackupTrackRecord(track: tracks[i], updatedAtMillis: -100 + i),
      ],
      favorites: const [
        BackupFavoriteRecord(trackId: 'local:opaque', createdAtMillis: -500),
        BackupFavoriteRecord(trackId: '115:file', createdAtMillis: 900),
      ],
      playlists: const [
        BackupPlaylistRecord(
          id: 10,
          name: '同名歌单',
          createdAtMillis: -200,
          updatedAtMillis: 100,
        ),
        BackupPlaylistRecord(
          id: 20,
          name: '同名歌单',
          createdAtMillis: 100,
          updatedAtMillis: 200,
        ),
      ],
      playlistItems: const [
        BackupPlaylistItemRecord(
          playlistId: 10,
          trackId: 'local:opaque',
          position: -5,
        ),
        BackupPlaylistItemRecord(
          playlistId: 10,
          trackId: '115:file',
          position: 50,
        ),
        BackupPlaylistItemRecord(
          playlistId: 10,
          trackId: 'offline:file',
          position: 50,
        ),
      ],
      history: const [
        BackupHistoryRecord(
          trackId: '115:file',
          lastPositionMs: -1,
          playCount: -10,
          lastPlayedAtMillis: -300,
        ),
        BackupHistoryRecord(
          trackId: 'local:opaque',
          lastPositionMs: 123456,
          playCount: 29,
          lastPlayedAtMillis: 500,
        ),
      ],
      localRoots: roots,
      reservedIdentityIds: const {'local:opaque', 'local:deleted-tombstone'},
    ),
    preferences: AppPreferencesSnapshot(
      themeMode: ThemeMode.system,
      volume: 0.375,
      muted: true,
      playbackMode: 'shuffle',
      playbackRate: 1.25,
      equalizer: EqualizerSettings(
        enabled: true,
        preampDb: -3,
        gains: [-12, -10, -8, -6, -4, -2, 0, 4, 8, 12],
      ),
      replayGain: ReplayGainSettings(
        mode: ReplayGainMode.album,
        preampDb: 3,
        fallbackDb: -2,
        preventClipping: false,
      ),
      crossfade: const CrossfadeSettings(
        enabled: true,
        duration: Duration(microseconds: 4321001),
      ),
      lyricOffsetsMs: const {'local:opaque': -500, 'deleted:old': 123},
      playbackSession: PlaybackSessionSnapshot(
        queueIds: ['local:opaque', '115:file', 'local:opaque', 'deleted:old'],
        currentIndex: 2,
        position: const Duration(microseconds: 12000123),
        nextUpIds: ['115:file', 'deleted:old'],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: ['115:file', 'local:opaque', '115:file', 'local:opaque'],
          cursor: 3,
          remainingIds: ['deleted:old', '115:file'],
        ),
      ),
    ),
  );
}

Map<String, dynamic> _envelope() =>
    jsonDecode(utf8.decode(_codec.encode(_archive()))) as Map<String, dynamic>;

Map<String, dynamic> _payload() =>
    jsonDecode(_envelope()['payload'] as String) as Map<String, dynamic>;

Uint8List _wrapPayload(String payload) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'format': BackupArchiveCodec.format,
      'version': BackupArchiveCodec.version,
      'payload': payload,
      'sha256': sha256.convert(utf8.encode(payload)).toString(),
    }),
  ),
);

Uint8List _changed(void Function(Map<String, dynamic>) change) {
  final payload = _payload();
  change(payload);
  return _wrapPayload(jsonEncode(payload));
}

Matcher _failure(BackupArchiveFailure reason) => isA<BackupArchiveException>()
    .having((error) => error.reason, 'reason', reason);

final class _OversizedBytes extends ListBase<int> {
  @override
  int get length => BackupArchiveCodec.maxArchiveBytes + 1;

  @override
  set length(int value) => throw StateError('must not mutate');

  @override
  int operator [](int index) => throw StateError('must not read');

  @override
  void operator []=(int index, int value) =>
      throw StateError('must not mutate');
}

void main() {
  test('complete archive roundtrips every field without rebinding media', () {
    final original = _archive();
    final bytes = _codec.encode(original);
    final envelope = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    expect(envelope['format'], 'tuneberth.backup');
    expect(envelope['version'], 1);
    expect(envelope.keys.toSet(), {'format', 'version', 'payload', 'sha256'});
    expect(
      envelope['sha256'],
      sha256.convert(utf8.encode(envelope['payload'] as String)).toString(),
    );
    final restored = _codec.decode(bytes);
    // Re-encoding checks every field in the defined record contract, rather
    // than testing only the subset surfaced by the library UI.
    expect(_codec.encode(restored), orderedEquals(bytes));
    expect(restored.sourceLibraryId, _origin);
    expect(restored.createdAtMillis, original.createdAtMillis);
    expect(
      restored.database.tracks[0].track.sourceType,
      MusicSourceType.cloud115,
    );
    expect(
      restored.database.tracks[1].track.filePath,
      '/previous-device/录音.flac',
    );
    expect(restored.database.tracks[1].track.localIdentityPinned, isTrue);
    expect(restored.database.tracks[0].track.fileSize, 9223372036854775807);
    expect(
      restored.database.tracks[0].track.fileModifiedMicros,
      -9223372036854775808,
    );
    expect(restored.database.tracks[0].track.isTemporary, isTrue);
    expect(restored.database.tracks[2].track.duration, isNull);
    expect(restored.database.tracks[2].track.artwork, isNull);
    expect(restored.database.history[0].playCount, -10);
    expect(restored.database.playlists.map((item) => item.name), [
      '同名歌单',
      '同名歌单',
    ]);
    expect(restored.database.playlistItems.map((item) => item.position), [
      -5,
      50,
      50,
    ]);
    expect(restored.database.reservedIdentityIds, {
      'local:opaque',
      'local:deleted-tombstone',
    });
    final prefs = restored.preferences;
    expect(prefs.equalizer, original.preferences.equalizer);
    expect(prefs.replayGain, original.preferences.replayGain);
    expect(prefs.crossfade, original.preferences.crossfade);
    expect(prefs.lyricOffsetsMs, original.preferences.lyricOffsetsMs);
    expect(prefs.playbackSession!.queueIds, [
      'local:opaque',
      '115:file',
      'local:opaque',
      'deleted:old',
    ]);
    expect(prefs.playbackSession!.position.inMicroseconds, 12000123);
    expect(prefs.playbackSession!.shuffle!.historyIds, [
      '115:file',
      'local:opaque',
      '115:file',
      'local:opaque',
    ]);
    expect(() => restored.database.playlists.clear(), throwsUnsupportedError);
    expect(() => prefs.lyricOffsetsMs.clear(), throwsUnsupportedError);
    expect(
      () => prefs.playbackSession!.queueIds.clear(),
      throwsUnsupportedError,
    );
  });

  test('uninitialized roots differ from initialized empty roots', () {
    final absent = _codec.decode(_codec.encode(_archive(roots: null)));
    final empty = _codec.decode(_codec.encode(_archive(roots: const [])));
    expect(absent.database.localRoots, isNull);
    expect(empty.database.localRoots, isEmpty);
  });

  test('checksum covers exact payload bytes including harmless whitespace', () {
    final envelope = _envelope();
    envelope['payload'] = ' ${envelope['payload']}';
    expect(
      () => _codec.decode(utf8.encode(jsonEncode(envelope))),
      throwsA(_failure(BackupArchiveFailure.checksumMismatch)),
    );
    final restored = _codec.decode(_wrapPayload(envelope['payload'] as String));
    expect(restored.sourceLibraryId, _origin);
  });

  test('checksum detects a changed payload before interpreting its data', () {
    final envelope = _envelope();
    envelope['payload'] = (envelope['payload'] as String).replaceFirst(
      '曲目',
      '篡改',
    );
    expect(
      () => _codec.decode(utf8.encode(jsonEncode(envelope))),
      throwsA(_failure(BackupArchiveFailure.checksumMismatch)),
    );
  });

  for (final version in [-1, 0, 2, 2147483647]) {
    test('unknown version $version is explicit and never guessed', () {
      final envelope = _envelope()..['version'] = version;
      expect(
        () => _codec.decode(utf8.encode(jsonEncode(envelope))),
        throwsA(_failure(BackupArchiveFailure.unsupportedVersion)),
      );
    });
  }

  final envelopeFailures = <String, void Function(Map<String, dynamic>)>{
    'wrong format': (value) => value['format'] = 'other.backup',
    'string version': (value) => value['version'] = '1',
    'fractional version': (value) => value['version'] = 1.0,
    'missing key': (value) => value.remove('sha256'),
    'unexpected credential field': (value) =>
        value['accessToken'] = 'private-token',
    'nonstring payload': (value) => value['payload'] = {},
    'uppercase checksum': (value) => value['sha256'] = 'A' * 64,
    'wrong checksum type': (value) => value['sha256'] = 123,
  };
  for (final invalid in envelopeFailures.entries) {
    test('rejects envelope ${invalid.key}', () {
      final envelope = _envelope();
      invalid.value(envelope);
      expect(
        () => _codec.decode(utf8.encode(jsonEncode(envelope))),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    });
  }

  final payloadFailures = <String, void Function(Map<String, dynamic>)>{
    'invalid library provenance': (value) =>
        value['sourceLibraryId'] = 'account:current',
    'uppercase library provenance': (value) =>
        value['sourceLibraryId'] = _origin.toUpperCase(),
    'negative creation': (value) => value['createdAtMillis'] = -1,
    'unknown metadata': (value) => value['accountId'] = 'private-account',
    'fractional revision': (value) =>
        value['database']['catalogRevision'] = 1.5,
    'negative revision': (value) => value['database']['localRevision'] = -1,
    'duplicate track id': (value) =>
        value['database']['tracks'].add(value['database']['tracks'][0]),
    'unknown source': (value) =>
        value['database']['tracks'][0]['sourceType'] = 'stream',
    'mistyped bool': (value) =>
        value['database']['tracks'][0]['metadataLoaded'] = 1,
    'mistyped integer': (value) =>
        value['database']['tracks'][0]['year'] = 2026.5,
    'missing track field': (value) =>
        value['database']['tracks'][0].remove('artist'),
    'empty identity': (value) => value['database']['tracks'][0]['id'] = '',
    'negative duration': (value) =>
        value['database']['tracks'][0]['durationMicroseconds'] = -1,
    'bad artwork uri': (value) =>
        value['database']['tracks'][0]['artwork'] = 'http://[',
    'normalizing artwork uri': (value) =>
        value['database']['tracks'][0]['artwork'] =
            'https://EXAMPLE.invalid/private space',
    'orphan favorite': (value) =>
        value['database']['favorites'][0]['trackId'] = 'deleted:old',
    'duplicate favorite': (value) =>
        value['database']['favorites'].add(value['database']['favorites'][0]),
    'duplicate playlist': (value) =>
        value['database']['playlists'].add(value['database']['playlists'][0]),
    'nonpositive playlist id': (value) =>
        value['database']['playlists'][0]['id'] = 0,
    'orphan playlist item': (value) =>
        value['database']['playlistItems'][0]['playlistId'] = 99,
    'orphan item track': (value) =>
        value['database']['playlistItems'][0]['trackId'] = 'deleted:old',
    'duplicate item primary key': (value) => value['database']['playlistItems']
        .add(value['database']['playlistItems'][0]),
    'fractional position': (value) =>
        value['database']['playlistItems'][0]['position'] = 1.5,
    'orphan history': (value) =>
        value['database']['history'][0]['trackId'] = 'deleted:old',
    'duplicate history': (value) =>
        value['database']['history'].add(value['database']['history'][0]),
    'duplicate reservation': (value) =>
        value['database']['reservedIdentityIds'].add('local:opaque'),
    'mistyped root': (value) => value['database']['localRoots'] = [1],
    'unknown theme': (value) => value['preferences']['themeMode'] = 'automatic',
    'out of range volume': (value) => value['preferences']['volume'] = 1.01,
    'out of range playback rate': (value) =>
        value['preferences']['playbackRate'] = 0.25,
    'unknown playback mode': (value) =>
        value['preferences']['playbackMode'] = 'random',
    'out of range gain': (value) =>
        value['preferences']['equalizer']['gains'][0] = 12.01,
    'truncated equalizer': (value) =>
        value['preferences']['equalizer']['gains'].removeLast(),
    'out of range preamp': (value) =>
        value['preferences']['equalizer']['preampDb'] = 1,
    'unknown replaygain mode': (value) =>
        value['preferences']['replayGain']['mode'] = 'auto',
    'out of range fallback': (value) =>
        value['preferences']['replayGain']['fallbackDb'] = 1,
    'mistyped replaygain flag': (value) =>
        value['preferences']['replayGain']['preventClipping'] = 1,
    'zero crossfade': (value) =>
        value['preferences']['crossfade']['durationMicroseconds'] = 0,
    'too long crossfade': (value) =>
        value['preferences']['crossfade']['durationMicroseconds'] = 12000001,
    'mistyped offset': (value) =>
        value['preferences']['lyricOffsetsMs']['local:opaque'] = 1.5,
    'out of range offset': (value) =>
        value['preferences']['lyricOffsetsMs']['local:opaque'] = 30001,
    'empty queue': (value) =>
        value['preferences']['playbackSession']['queueIds'] = [],
    'invalid queue index': (value) =>
        value['preferences']['playbackSession']['currentIndex'] = 4,
    'negative playback position': (value) =>
        value['preferences']['playbackSession']['positionMicroseconds'] = -1,
    'too long playback position': (value) =>
        value['preferences']['playbackSession']['positionMicroseconds'] =
            31536000000001,
    'unknown next up identity': (value) =>
        value['preferences']['playbackSession']['nextUpIds'] = ['absent'],
    'duplicate next up identity': (value) =>
        value['preferences']['playbackSession']['nextUpIds'] = [
          '115:file',
          '115:file',
        ],
    'mismatched shuffle cursor': (value) =>
        value['preferences']['playbackSession']['shuffle']['cursor'] = 0,
    'current track remaining': (value) =>
        value['preferences']['playbackSession']['shuffle']['remainingIds'] = [
          'local:opaque',
        ],
    'unknown shuffle history': (value) =>
        value['preferences']['playbackSession']['shuffle']['historyIds'][0] =
            'absent',
    'duplicate shuffle remaining': (value) =>
        value['preferences']['playbackSession']['shuffle']['remainingIds'] = [
          '115:file',
          '115:file',
        ],
  };
  for (final invalid in payloadFailures.entries) {
    test('rejects payload ${invalid.key} without tolerant repair', () {
      expect(
        () => _codec.decode(_changed(invalid.value)),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    });
  }

  test('duplicate and escaped-equivalent JSON keys cannot shadow fields', () {
    final envelope = utf8.decode(_codec.encode(_archive()));
    final duplicateEnvelope = envelope.replaceFirst(
      '"version":1',
      '"version":2,"version":1',
    );
    expect(
      () => _codec.decode(utf8.encode(duplicateEnvelope)),
      throwsA(_failure(BackupArchiveFailure.invalid)),
    );
    final payload = jsonEncode(_payload()).replaceFirst(
      '"sourceLibraryId":',
      '"sourceLibraryId":"$_origin","\\u0073ourceLibraryId":',
    );
    expect(
      () => _codec.decode(_wrapPayload(payload)),
      throwsA(_failure(BackupArchiveFailure.invalid)),
    );
  });

  test('unpaired surrogate text is rejected on encode and decode', () {
    final payload = _payload();
    payload['database']['tracks'][0]['title'] = String.fromCharCode(0xd800);
    expect(
      () => _codec.decode(_wrapPayload(jsonEncode(payload))),
      throwsA(_failure(BackupArchiveFailure.invalid)),
    );
    final original = _archive();
    final badDatabase = _databaseWithTracks([
      BackupTrackRecord(
        track: _track(
          'a',
          MusicSourceType.local,
        ).copyWith(title: String.fromCharCode(0xdc00)),
        updatedAtMillis: 0,
      ),
    ]);
    expect(
      () => _codec.encode(_withDatabase(original, badDatabase)),
      throwsA(_failure(BackupArchiveFailure.invalid)),
    );
  });

  test('oversized external input is rejected before reading its bytes', () {
    expect(
      () => _codec.decode(_OversizedBytes()),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
  });

  test('invalid byte values and UTF8 are rejected without leaking input', () {
    for (final bytes in <List<int>>[
      [],
      [256],
      [-1],
      [0xc0, 0xaf],
      [0xed, 0xa0, 0x80],
      [0xef, 0xbb, 0xbf, 0x7b, 0x7d],
    ]) {
      expect(
        () => _codec.decode(bytes),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    }
    final bytes = _codec.encode(_archive());
    expect(
      () => _codec.decode(bytes.sublist(0, bytes.length - 10)),
      throwsA(_failure(BackupArchiveFailure.invalid)),
    );
  });

  test('deep JSON is bounded before Dart JSON decoding', () {
    final deep =
        '${'[' * (BackupArchiveCodec.maxJsonDepth + 2)}0${']' * (BackupArchiveCodec.maxJsonDepth + 2)}';
    expect(
      () => _codec.decode(_wrapPayload(deep)),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
    expect(
      () => _codec.decode(utf8.encode(deep)),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
  });

  test('oversized string is bounded after unescaping', () {
    final payload = _payload();
    payload['database']['tracks'][0]['lyrics'] =
        'x' * (BackupArchiveCodec.maxStringCodeUnits + 1);
    expect(
      () => _codec.decode(_wrapPayload(jsonEncode(payload))),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
  });

  test('track and aggregate row limits fail export before map allocation', () {
    final track = BackupTrackRecord(
      track: _track('a', MusicSourceType.local),
      updatedAtMillis: 0,
    );
    final tooManyTracks = _databaseWithTracks(
      List.filled(BackupArchiveCodec.maxTracks + 1, track),
    );
    expect(
      () => _codec.encode(_withDatabase(_archive(), tooManyTracks)),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
    final tooManyRows = MusicDatabaseBackupSnapshot(
      catalogRevision: 0,
      localRevision: 0,
      tracks: const [],
      favorites: List.filled(
        BackupArchiveCodec.maxCollectionRows + 1,
        const BackupFavoriteRecord(trackId: 'a', createdAtMillis: 0),
      ),
      playlists: const [],
      playlistItems: const [],
      history: const [],
      localRoots: null,
      reservedIdentityIds: const [],
    );
    expect(
      () => _codec.encode(_withDatabase(_archive(), tooManyRows)),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
  });

  test('UTF8 byte bound stops large export even below text and row limits', () {
    final longTitle = '中' * BackupArchiveCodec.maxStringCodeUnits;
    final tracks = [
      for (var i = 0; i < 12; i++)
        BackupTrackRecord(
          track: _track(
            'local:$i',
            MusicSourceType.local,
          ).copyWith(title: longTitle),
          updatedAtMillis: 0,
        ),
    ];
    expect(
      () =>
          _codec.encode(_withDatabase(_archive(), _databaseWithTracks(tracks))),
      throwsA(_failure(BackupArchiveFailure.tooLarge)),
    );
  });

  test('safe errors do not expose stored paths or token-like values', () {
    final bytes = _changed((value) {
      value['database']['tracks'][0]['sourceType'] =
          '/private/path?token=secret';
    });
    try {
      _codec.decode(bytes);
      fail('must reject invalid archive');
    } on BackupArchiveException catch (error) {
      expect(error.toString(), '备份文件无效，请选择完整的 Tuneberth 备份');
      expect(error.toString(), isNot(contains('private')));
      expect(error.toString(), isNot(contains('secret')));
    }
  });
}

MusicDatabaseBackupSnapshot _databaseWithTracks(
  List<BackupTrackRecord> tracks,
) => MusicDatabaseBackupSnapshot(
  catalogRevision: 0,
  localRevision: 0,
  tracks: tracks,
  favorites: const [],
  playlists: const [],
  playlistItems: const [],
  history: const [],
  localRoots: null,
  reservedIdentityIds: const [],
);

BackupArchive _withDatabase(
  BackupArchive original,
  MusicDatabaseBackupSnapshot database,
) => BackupArchive(
  sourceLibraryId: original.sourceLibraryId,
  createdAtMillis: original.createdAtMillis,
  database: database,
  preferences: original.preferences,
);
