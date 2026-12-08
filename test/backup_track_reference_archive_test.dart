import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

const _codec = BackupArchiveCodec();
const _library = '0123456789abcdef0123456789abcdef';
const _originalLibrary = 'fedcba9876543210fedcba9876543210';
const _knownOrigin = RestoredTrackOrigin(
  libraryId: _originalLibrary,
  trackId: 'local:original',
  sourceType: MusicSourceType.local,
  wasLocalIdentityPinned: true,
);
const _unknownReference = RestoredTrackReference(
  libraryId: _originalLibrary,
  trackId: 'missing:原始🎵',
);
const _knownReference = RestoredTrackReference(
  libraryId: _originalLibrary,
  trackId: 'local:original',
  knownOrigin: _knownOrigin,
);

BackupArchive _archive({
  Map<String, RestoredTrackReference> references = const {},
  List<BackupTrackRecord> tracks = const [],
  List<BackupFavoriteRecord> favorites = const [],
}) => BackupArchive(
  sourceLibraryId: _library,
  createdAtMillis: 1796600000123,
  database: MusicDatabaseBackupSnapshot(
    catalogRevision: 2,
    localRevision: 1,
    tracks: tracks,
    favorites: favorites,
    playlists: const [],
    playlistItems: const [],
    history: const [],
    localRoots: const [],
    reservedIdentityIds: const {},
    trackReferences: references,
  ),
  preferences: AppPreferencesSnapshot(
    themeMode: ThemeMode.dark,
    volume: 0.5,
    muted: false,
    playbackMode: 'sequence',
    playbackRate: 1,
    equalizer: EqualizerSettings(),
    replayGain: ReplayGainSettings(),
    crossfade: const CrossfadeSettings(),
    lyricOffsetsMs: const {},
    playbackSession: null,
  ),
);

BackupTrackRecord _rawLocal({bool pinned = false}) => BackupTrackRecord(
  track: MusicTrack(
    id: 'local:raw',
    sourceId: '/untrusted/old-device.flac',
    sourceType: MusicSourceType.local,
    title: 'Raw local song',
    filePath: '/untrusted/old-device.flac',
    localIdentityPinned: pinned,
  ),
  updatedAtMillis: 1,
);

BackupTrackRecord _restoredLocal() => BackupTrackRecord(
  track: MusicTrack(
    id: _knownReference.mappedId,
    sourceId: 'retained-logical-source',
    sourceType: MusicSourceType.unresolved,
    title: 'Restored song',
    restoredFrom: _knownOrigin,
  ),
  updatedAtMillis: 1,
);

Uint8List _v3Bytes(BackupArchive archive) {
  // This suite exercises the historical v3 contract, not today's writer.
  // Never drop a user override (including an explicit reset) to forge v3.
  expect(archive.database.metadataOverrides, isEmpty);
  final bytes = _codec.legacyVersionBytes(archive).first;
  expect((jsonDecode(utf8.decode(bytes)) as Map)['version'], 3);
  return bytes;
}

Map<String, dynamic> _payload([BackupArchive? archive]) {
  final envelope = jsonDecode(
    utf8.decode(_v3Bytes(archive ?? _archive())),
  ) as Map<String, dynamic>;
  return jsonDecode(envelope['payload'] as String) as Map<String, dynamic>;
}

Uint8List _wrap(Map<String, dynamic> payload, {int version = 3}) {
  final text = jsonEncode(payload);
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'format': BackupArchiveCodec.format,
        'version': version,
        'payload': text,
        'sha256': sha256.convert(utf8.encode(text)).toString(),
      }),
    ),
  );
}

Uint8List _changed(void Function(Map<String, dynamic>) change) {
  final payload = _payload(
    _archive(references: const {'missing:alias': _unknownReference}),
  );
  change(payload);
  return _wrap(payload);
}

Map<String, dynamic> _conflictingOriginPayload() {
  final payload = _payload(_archive(tracks: [_rawLocal()]));
  final tracks = payload['database']['tracks'] as List;
  final raw = tracks.single as Map<String, dynamic>;
  final origin = RestoredTrackOrigin(
    libraryId: _library,
    trackId: raw['id'] as String,
    sourceType: MusicSourceType.local,
  );
  raw['sourceType'] = MusicSourceType.cloud115.name;
  tracks.add({
    ...raw,
    'id': backupRestoredTrackId(origin.libraryId, origin.trackId),
    'sourceType': MusicSourceType.unresolved.name,
    'restoredFrom': origin.toJson(),
  });
  return payload;
}

Matcher _failure(BackupArchiveFailure reason) => isA<BackupArchiveException>()
    .having((error) => error.reason, 'reason', reason);

void main() {
  group('restored reference value contract', () {
    test(
      'unknown reference has explicit null knowledge and canonical mapping',
      () {
        _unknownReference.validate();
        final value = _unknownReference.toJson();

        expect(value.keys.toSet(), {'libraryId', 'trackId', 'knownOrigin'});
        expect(value['knownOrigin'], isNull);
        expect(RestoredTrackReference.fromJson(value), _unknownReference);
        expect(
          _unknownReference.mappedId,
          backupRestoredTrackId(_originalLibrary, 'missing:原始🎵'),
        );
      },
    );

    test('known reference preserves flat origin without another namespace', () {
      final result = RestoredTrackReference.fromJson(_knownReference.toJson());

      expect(result, _knownReference);
      expect(result.knownOrigin, _knownOrigin);
      expect(
        result.mappedId,
        backupRestoredTrackId(_originalLibrary, 'local:original'),
      );
      expect(
        result.mappedId,
        isNot(backupRestoredTrackId(_library, _knownReference.mappedId)),
      );
    });

    test(
      'merging enriches knowledge and retains pinned evidence symmetrically',
      () {
        const unknown = RestoredTrackReference(
          libraryId: _originalLibrary,
          trackId: 'local:original',
        );
        const unpinned = RestoredTrackReference(
          libraryId: _originalLibrary,
          trackId: 'local:original',
          knownOrigin: RestoredTrackOrigin(
            libraryId: _originalLibrary,
            trackId: 'local:original',
            sourceType: MusicSourceType.local,
          ),
        );

        expect(unknown.mergedWith(_knownReference), _knownReference);
        expect(_knownReference.mergedWith(unknown), _knownReference);
        expect(unpinned.mergedWith(_knownReference), _knownReference);
        expect(_knownReference.mergedWith(unpinned), _knownReference);
        expect(unpinned.knownOrigin!.wasLocalIdentityPinned, isFalse);
        expect(unknown.knownOrigin, isNull);
      },
    );

    test('merging different identities or known source types fails closed', () {
      const cloud = RestoredTrackReference(
        libraryId: _originalLibrary,
        trackId: 'local:original',
        knownOrigin: RestoredTrackOrigin(
          libraryId: _originalLibrary,
          trackId: 'local:original',
          sourceType: MusicSourceType.cloud115,
        ),
      );
      for (final other in [_unknownReference, cloud]) {
        expect(() => _knownReference.mergedWith(other), throwsFormatException);
        expect(() => other.mergedWith(_knownReference), throwsFormatException);
      }
    });
  });

  group('archive v3 reference contract', () {
    test('empty references are explicit in v3 and roundtrip', () {
      final bytes = _v3Bytes(_archive());
      final envelope = jsonDecode(utf8.decode(bytes)) as Map;
      final payload = jsonDecode(envelope['payload'] as String) as Map;

      expect(
        (payload['database'] as Map).containsKey('metadataOverrides'),
        isFalse,
      );
      expect(envelope['version'], 3);
      expect(payload['database']['trackReferences'], isEmpty);
      expect(_codec.decode(bytes).database.trackReferences, isEmpty);
      expect(_v3Bytes(_codec.decode(bytes)), bytes);
    });

    test('unknown and known references preserve raw keys and flat origins', () {
      final original = _archive(
        references: const {
          'raw:missing': _unknownReference,
          'raw:known': _knownReference,
        },
      );
      final bytes = _v3Bytes(original);
      final result = _codec.decode(bytes);

      expect(
        result.database.trackReferences,
        original.database.trackReferences,
      );
      expect(result.database.trackReferences.keys, [
        'raw:missing',
        'raw:known',
      ]);
      expect(
        result.database.trackReferences['raw:missing']!.knownOrigin,
        isNull,
      );
      expect(
        result.database.trackReferences['raw:known']!.knownOrigin,
        _knownOrigin,
      );
      expect(_v3Bytes(result), bytes);
      final rows = _payload(original)['database']['trackReferences'] as List;
      expect(rows.first, {
        'id': 'raw:missing',
        'reference': _unknownReference.toJson(),
      });
    });

    test(
      'snapshot defensively copies references and decoded maps are immutable',
      () {
        final values = <String, RestoredTrackReference>{
          'raw': _unknownReference,
        };
        final original = _archive(references: values);
        values.clear();
        final result = _codec.decode(_v3Bytes(original));

        expect(original.database.trackReferences, {'raw': _unknownReference});
        expect(result.database.trackReferences, {'raw': _unknownReference});
        expect(
          () => original.database.trackReferences.clear(),
          throwsUnsupportedError,
        );
        expect(
          () => result.database.trackReferences['extra'] = _knownReference,
          throwsUnsupportedError,
        );
      },
    );

    test('references never synthesize playable tracks or clear quarantine', () {
      final referencesOnly = _codec.decode(
        _v3Bytes(_archive(references: const {'raw': _knownReference})),
      );
      expect(referencesOnly.database.tracks, isEmpty);
      expect(
        referencesOnly.database.trackReferences['raw']!.knownOrigin!.sourceType,
        MusicSourceType.local,
      );

      final unresolved = _codec
          .decode(
            _v3Bytes(
              _archive(
                references: {_knownReference.mappedId: _knownReference},
                tracks: [_restoredLocal()],
              ),
            ),
          )
          .database
          .tracks
          .single
          .track;
      expect(unresolved.needsRelink, isTrue);
      expect(unresolved.sourceType, MusicSourceType.unresolved);
      expect(unresolved.isLocal, isFalse);
      expect(unresolved.isCloud, isFalse);
      expect(unresolved.isOffline, isFalse);
    });

    test('same origin aliases may differ only in local pinned evidence', () {
      const unpinned = RestoredTrackReference(
        libraryId: _originalLibrary,
        trackId: 'local:original',
        knownOrigin: RestoredTrackOrigin(
          libraryId: _originalLibrary,
          trackId: 'local:original',
          sourceType: MusicSourceType.local,
        ),
      );
      final result = _codec.decode(
        _v3Bytes(
          _archive(
            references: {
              'first:alias': unpinned,
              'second:alias': _knownReference,
              _knownReference.mappedId: unpinned,
            },
            tracks: [_restoredLocal()],
          ),
        ),
      );

      expect(result.database.trackReferences.length, 3);
      expect(result.database.trackReferences['first:alias'], unpinned);
      expect(result.database.trackReferences['second:alias'], _knownReference);
      expect(result.database.tracks.single.track.restoredFrom, _knownOrigin);
    });

    test('matching raw track reference permits a local pinned difference', () {
      const reference = RestoredTrackReference(
        libraryId: _library,
        trackId: 'local:raw',
        knownOrigin: RestoredTrackOrigin(
          libraryId: _library,
          trackId: 'local:raw',
          sourceType: MusicSourceType.local,
        ),
      );
      final result = _codec.decode(
        _v3Bytes(
          _archive(
            references: const {'local:raw': reference},
            tracks: [_rawLocal(pinned: true)],
          ),
        ),
      );

      expect(result.database.trackReferences['local:raw'], reference);
      expect(result.database.tracks.single.track.localIdentityPinned, isTrue);
    });

    test('conflicting known type for a real track is rejected on export', () {
      const reference = RestoredTrackReference(
        libraryId: _library,
        trackId: 'local:raw',
        knownOrigin: RestoredTrackOrigin(
          libraryId: _library,
          trackId: 'local:raw',
          sourceType: MusicSourceType.cloud115,
        ),
      );

      expect(
        () => _v3Bytes(
          _archive(
            references: const {'local:raw': reference},
            tracks: [_rawLocal()],
          ),
        ),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    });

    test(
      'conflicting reference identity for a real track is rejected on import',
      () {
        final payload = _payload(_archive(tracks: [_rawLocal()]));
        payload['database']['trackReferences'] = [
          {'id': 'local:raw', 'reference': _knownReference.toJson()},
        ];

        expect(
          () => _codec.decode(_wrap(payload)),
          throwsA(_failure(BackupArchiveFailure.invalid)),
        );
      },
    );

    test('same origin aliases cannot disagree about known source type', () {
      final payload = _payload(
        _archive(references: const {'first:alias': _knownReference}),
      );
      final second = _knownReference.toJson();
      second['knownOrigin'] = {
        ..._knownOrigin.toJson(),
        'sourceType': 'cloud115',
        'wasLocalIdentityPinned': false,
      };
      (payload['database']['trackReferences'] as List).add({
        'id': 'second:alias',
        'reference': second,
      });

      expect(
        () => _codec.decode(_wrap(payload)),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    });

    final invalidRows = <String, void Function(Map<String, dynamic>)>{
      'missing reference collection': (payload) =>
          payload['database'].remove('trackReferences'),
      'null reference collection': (payload) =>
          payload['database']['trackReferences'] = null,
      'object reference collection': (payload) =>
          payload['database']['trackReferences'] = {},
      'duplicate reference key': (payload) =>
          payload['database']['trackReferences'].add(
            payload['database']['trackReferences'].first,
          ),
      'missing row ID': (payload) =>
          payload['database']['trackReferences'][0].remove('id'),
      'missing row reference': (payload) =>
          payload['database']['trackReferences'][0].remove('reference'),
      'unknown row field': (payload) =>
          payload['database']['trackReferences'][0]['url'] =
              'https://private.invalid',
      'empty row ID': (payload) =>
          payload['database']['trackReferences'][0]['id'] = '',
      'nonstring row ID': (payload) =>
          payload['database']['trackReferences'][0]['id'] = 9,
      'overlong row ID': (payload) =>
          payload['database']['trackReferences'][0]['id'] = 'x' * 513,
      'null reference': (payload) =>
          payload['database']['trackReferences'][0]['reference'] = null,
      'missing knownOrigin key': (payload) =>
          payload['database']['trackReferences'][0]['reference'].remove(
            'knownOrigin',
          ),
      'unknown reference field': (payload) =>
          payload['database']['trackReferences'][0]['reference']['playable'] =
              true,
      'invalid library ID': (payload) =>
          payload['database']['trackReferences'][0]['reference']['libraryId'] =
              'NOT-A-LIBRARY',
      'uppercase library ID': (payload) =>
          payload['database']['trackReferences'][0]['reference']['libraryId'] =
              _originalLibrary.toUpperCase(),
      'empty original track ID': (payload) =>
          payload['database']['trackReferences'][0]['reference']['trackId'] =
              '',
      'overlong original track ID': (payload) =>
          payload['database']['trackReferences'][0]['reference']['trackId'] =
              'x' * 513,
      'nonstring original track ID': (payload) =>
          payload['database']['trackReferences'][0]['reference']['trackId'] = 7,
      'nonobject known origin': (payload) =>
          payload['database']['trackReferences'][0]['reference']['knownOrigin'] =
              false,
      'known origin missing fields': (payload) =>
          payload['database']['trackReferences'][0]['reference']['knownOrigin'] =
              {},
      'known origin is unresolved': (payload) =>
          payload['database']['trackReferences'][0]['reference']['knownOrigin'] =
              {..._knownOrigin.toJson(), 'sourceType': 'unresolved'},
      'known origin mismatches reference': (payload) =>
          payload['database']['trackReferences'][0]['reference']['knownOrigin'] =
              _knownOrigin.toJson(),
      'known origin unknown field': (payload) =>
          payload['database']['trackReferences'][0]['reference']['knownOrigin'] =
              {..._knownOrigin.toJson(), 'pickCode': 'not-an-authorization'},
    };

    for (final entry in invalidRows.entries) {
      test('strict v3 rejects ${entry.key}', () {
        expect(
          () => _codec.decode(_changed(entry.value)),
          throwsA(
            _failure(
              entry.key == 'overlong row ID'
                  ? BackupArchiveFailure.tooLarge
                  : BackupArchiveFailure.invalid,
            ),
          ),
        );
      });
    }

    test('invalid UTF-16 identities cannot be repaired by JSON encoding', () {
      for (final invalidId in [
        String.fromCharCode(0xd800),
        String.fromCharCode(0xdc00),
      ]) {
        final reference = RestoredTrackReference(
          libraryId: _library,
          trackId: invalidId,
        );
        expect(reference.validate, throwsFormatException);
        expect(
          () => _v3Bytes(_archive(references: {'alias': reference})),
          throwsA(_failure(BackupArchiveFailure.invalid)),
        );
        expect(
          () => _v3Bytes(_archive(references: {invalidId: _unknownReference})),
          throwsA(_failure(BackupArchiveFailure.invalid)),
        );
      }
    });

    test('reference rows contribute to export aggregate collection limit', () {
      final original = _archive(
        references: const {'one': _unknownReference},
        // The count must fail before these deliberately invalid duplicate
        // rows are interpreted, proving the reference adds the excess row.
        favorites: List.filled(
          BackupArchiveCodec.maxCollectionRows,
          const BackupFavoriteRecord(trackId: 'missing', createdAtMillis: 0),
        ),
      );

      expect(
        () => _v3Bytes(original),
        throwsA(_failure(BackupArchiveFailure.tooLarge)),
      );
    });

    test('reference rows contribute to import aggregate collection limit', () {
      final payload = _payload(
        _archive(references: const {'one': _unknownReference}),
      );
      payload['database']['favorites'] = List.filled(
        BackupArchiveCodec.maxCollectionRows,
        <String, Object?>{},
      );

      expect(
        () => _codec.decode(_wrap(payload)),
        throwsA(_failure(BackupArchiveFailure.tooLarge)),
      );
    });

    test('reference collection has its own bounded row count', () {
      final payload = _payload();
      payload['database']['trackReferences'] = List.filled(
        BackupArchiveCodec.maxCollectionRows + 1,
        null,
      );

      expect(
        () => _codec.decode(_wrap(payload)),
        throwsA(_failure(BackupArchiveFailure.tooLarge)),
      );
    });
  });

  group('strict older archive contracts', () {
    for (final version in [1, 2, 3]) {
      test('v$version rejects the v4 metadata collection even when empty', () {
        final payload = _payload(_archive(tracks: [_rawLocal()]));
        final database = payload['database'] as Map;
        if (version < 3) database.remove('trackReferences');
        if (version < 2) {
          database.remove('restoredIdentityReservations');
          database.remove('restoredPlaylistTombstones');
          for (final track in database['tracks'] as List) {
            (track as Map).remove('restoredFrom');
          }
        }
        database['metadataOverrides'] = <Object?>[];
        expect(
          () => _codec.decode(_wrap(payload, version: version)),
          throwsA(_failure(BackupArchiveFailure.invalid)),
        );
      });
    }

    test(
      'v2 preserves old alias acceptance and bytes while v3 rejects conflicts',
      () {
        // Build from a valid base without asking the v3 writer to admit the
        // conflict. The old v2 codec checked actual IDs, not merged origins.
        final payload = _conflictingOriginPayload();
        final database = payload['database'] as Map<String, dynamic>;
        database.remove('trackReferences');
        final legacyBytes = _wrap(payload, version: 2);

        final decoded = _codec.decode(legacyBytes);

        expect(decoded.database.trackReferences, isEmpty);
        expect(decoded.database.tracks, hasLength(2));
        expect(
          decoded.database.tracks.map((record) => record.track.sourceType),
          [MusicSourceType.cloud115, MusicSourceType.unresolved],
        );
        expect(
          _codec.previousVersionBytes(decoded),
          orderedEquals(legacyBytes),
        );
        expect(
          () => _v3Bytes(decoded),
          throwsA(_failure(BackupArchiveFailure.invalid)),
        );

        database['trackReferences'] = <Object?>[];
        expect(
          () => _codec.decode(_wrap(payload)),
          throwsA(_failure(BackupArchiveFailure.invalid)),
        );
      },
    );

    test('v1 keeps rejecting unresolved rows without provenance fields', () {
      final payload = _conflictingOriginPayload();
      final database = payload['database'] as Map<String, dynamic>;
      database.remove('trackReferences');
      database.remove('restoredIdentityReservations');
      database.remove('restoredPlaylistTombstones');
      for (final track in database['tracks'] as List) {
        (track as Map).remove('restoredFrom');
      }

      expect(
        () => _codec.decode(_wrap(payload, version: 1)),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    });

    test('v2 without the new collection remains readable', () {
      final payload = _payload(_archive(tracks: [_rawLocal()]));
      payload['database'].remove('trackReferences');

      final result = _codec.decode(_wrap(payload, version: 2));

      expect(result.database.trackReferences, isEmpty);
      expect(result.database.tracks.single.track.id, 'local:raw');
      expect(jsonDecode(utf8.decode(_v3Bytes(result)))['version'], 3);
    });

    test('v1 without v2 or v3 fields remains readable', () {
      final payload = _payload(_archive(tracks: [_rawLocal()]));
      final database = payload['database'] as Map;
      database.remove('trackReferences');
      database.remove('restoredIdentityReservations');
      database.remove('restoredPlaylistTombstones');
      for (final track in database['tracks'] as List) {
        (track as Map).remove('restoredFrom');
      }

      final result = _codec.decode(_wrap(payload, version: 1));

      expect(result.database.trackReferences, isEmpty);
      expect(result.database.restoredIdentityReservations, isEmpty);
      expect(result.database.restoredPlaylistTombstones, isEmpty);
      expect(result.database.tracks.single.track.id, 'local:raw');
    });

    for (final oldVersion in [1, 2]) {
      test(
        'v$oldVersion rejects the v3 field rather than silently dropping it',
        () {
          final payload = _payload();
          if (oldVersion == 1) {
            payload['database'].remove('restoredIdentityReservations');
            payload['database'].remove('restoredPlaylistTombstones');
          }

          expect(
            () => _codec.decode(_wrap(payload, version: oldVersion)),
            throwsA(_failure(BackupArchiveFailure.invalid)),
          );
        },
      );
    }

    test('v2 still requires its original exact field contract', () {
      final payload = _payload();
      payload['database'].remove('trackReferences');
      payload['database'].remove('restoredIdentityReservations');

      expect(
        () => _codec.decode(_wrap(payload, version: 2)),
        throwsA(_failure(BackupArchiveFailure.invalid)),
      );
    });
  });
}
