import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _tree = 'content://test.documents/tree/Music%3ARoot';
const _document =
    'content://test.documents/tree/Music%3ARoot/document/Music%3ARoot%2FTrack.MP3';
const _sha1 = '0123456789abcdef0123456789abcdef01234567';
const _channel = MethodChannel(AndroidSafLibrary.channelName);
const _codec = StandardMethodCodec();

Map<String, Object?> _record({String uri = _document}) => {
  'documentId': 'Music:Root/Track.MP3',
  'uri': uri,
  'parentUri':
      'content://test.documents/tree/Music%3ARoot/document/Music%3ARoot',
  'name': '01. Artist - Track.MP3',
  'size': 4096,
  'modifiedMillis': 1700000000123,
  'sha1': _sha1,
  'title': 'Tagged title',
  'artist': 'Tagged artist',
  'album': 'Album',
  'albumArtist': 'Album artist',
  'genre': 'Rock',
  'year': 2026,
  'trackNumber': 2,
  'discNumber': 1,
  'durationMillis': 61001,
  'bitrate': 320000,
  'sampleRate': 48000,
  'coverPath': '/data/user/0/de.tyverse.tuneberth/cache/saf_artwork/art.img',
  'lyrics': '[00:01.00]A sidecar line',
  'metadataLoaded': true,
};

Matcher _safError(String code) =>
    isA<AndroidSafException>().having((error) => error.code, 'code', code);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AndroidSafLibrary library;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) respond;

  setUp(() {
    calls = [];
    respond = (call) async => switch (call.method) {
      'persistedTrees' || 'scanTree' => <Object?>[],
      'cancelScan' => true,
      _ => null,
    };
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return respond(call);
    });
    library = AndroidSafLibrary(
      cancellationPollInterval: const Duration(milliseconds: 5),
    );
  });

  tearDown(() async {
    await library.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  Future<void> progress(String id, int count) async {
    final done = Completer<void>();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      AndroidSafLibrary.channelName,
      _codec.encodeMethodCall(
        MethodCall('scanProgress', {
          'scanId': id,
          'scanned': count,
          'found': count,
        }),
      ),
      (_) => done.complete(),
    );
    await done.future;
  }

  test(
    'picker dismissal returns null and passes the exact initial URI',
    () async {
      expect(await library.pickTree(initialUri: Uri.parse(_tree)), isNull);
      expect(calls.single.method, 'pickTree');
      expect(calls.single.arguments, {'initialUri': _tree});
    },
  );

  test('picker exposes verified persisted tree data', () async {
    respond = (_) async => {
      'uri': _tree,
      'name': 'Music',
      'readable': true,
      'persistedAtMillis': 1700000000000,
    };
    final picked = await library.pickTree();
    expect(picked!.uri.toString(), _tree);
    expect(picked.name, 'Music');
    expect(picked.readable, isTrue);
    expect(picked.persistedAtMillis, 1700000000000);
  });

  test(
    'failed persisted permission verification is not picker success',
    () async {
      respond = (_) async => throw PlatformException(
        code: 'GRANT_DENIED',
        message: 'Provider did not persist a read grant',
      );
      await expectLater(library.pickTree(), throwsA(_safError('GRANT_DENIED')));
    },
  );

  test(
    'persisted roots retain revoked/unmounted entries for recovery',
    () async {
      respond = (_) async => [
        {'uri': _tree, 'name': 'Music', 'readable': true},
        {
          'uri': 'content://test.documents/tree/Unmounted',
          'name': '',
          'readable': false,
          'errorCode': 'SOURCE_UNAVAILABLE',
          'errorMessage': 'Volume is unmounted',
        },
      ];
      final trees = await library.persistedTrees();
      expect(trees, hasLength(2));
      expect(trees.last.readable, isFalse);
      expect(trees.last.errorCode, 'SOURCE_UNAVAILABLE');
      expect(trees.last.errorMessage, 'Volume is unmounted');
      respond = (_) async => null;
      await library.releaseGrant(trees.last.uri);
      expect(calls.last.arguments, {
        'treeUri': 'content://test.documents/tree/Unmounted',
      });
    },
  );

  test(
    'scan maps content identity, tags, fingerprint, artwork and LRC',
    () async {
      respond = (_) async => [_record()];
      final track = (await library.scanTree(Uri.parse(_tree))).single;
      expect(track.id, startsWith('local:saf:'));
      expect(track.sourceId, _tree);
      expect(track.sourceType, MusicSourceType.local);
      expect(track.filePath, _document);
      expect(track.parentId, contains('/document/Music%3ARoot'));
      expect(track.fileName, '01. Artist - Track.MP3');
      expect(track.extension, 'mp3');
      expect(track.title, 'Tagged title');
      expect(track.artist, 'Tagged artist');
      expect(track.album, 'Album');
      expect(track.albumArtist, 'Album artist');
      expect(track.genre, 'Rock');
      expect(track.year, 2026);
      expect(track.trackNumber, 2);
      expect(track.discNumber, 1);
      expect(track.duration, const Duration(milliseconds: 61001));
      expect(track.bitrate, 320000);
      expect(track.sampleRate, 48000);
      expect(track.sha1, _sha1);
      expect(track.fileSize, 4096);
      expect(track.modifiedAt, 1700000000);
      expect(track.fileModifiedMicros, 1700000000123000);
      expect(track.artwork, Uri.file(track.coverPath));
      expect(track.lyrics, '[00:01.00]A sidecar line');
      expect(track.metadataLoaded, isTrue);
    },
  );

  test(
    'unsupported tags retain filename fallback and unknown stat is uncached',
    () async {
      respond = (_) async => [
        {
          ..._record(),
          'title': '',
          'artist': '',
          'durationMillis': 0,
          'coverPath': '',
          'size': -1,
          'modifiedMillis': 0,
          'metadataLoaded': false,
        },
      ];
      final track = (await library.scanTree(Uri.parse(_tree))).single;
      expect(track.title, 'Track');
      expect(track.artist, 'Artist');
      expect(track.duration, isNull);
      expect(track.artwork, isNull);
      expect(track.fileSize, 0);
      expect(track.fileModifiedMicros, 0);
      expect(track.metadataLoaded, isFalse);
      await library.scanTree(Uri.parse(_tree), existingTracks: [track]);
      expect((calls.last.arguments as Map)['previous'], isEmpty);
    },
  );

  test(
    'only real SHA-1 plus millisecond fingerprints qualify for reuse',
    () async {
      const cached = MusicTrack(
        id: 'old',
        sourceId: _tree,
        sourceType: MusicSourceType.local,
        title: 'Track',
        filePath: _document,
        fileSize: 4096,
        fileModifiedMicros: 1700000000123000,
        sha1: _sha1,
      );
      await library.scanTree(
        Uri.parse(_tree),
        existingTracks: [
          cached,
          cached.copyWith(filePath: 'C:\\Music\\track.mp3'),
          cached.copyWith(fileModifiedMicros: 0),
          cached.copyWith(fileModifiedMicros: 1700000000123001),
          cached.copyWith(sha1: ''),
          cached.copyWith(sourceType: MusicSourceType.cloud115),
        ],
      );
      expect((calls.single.arguments as Map)['previous'], [
        {
          'uri': _document,
          'size': 4096,
          'modifiedMillis': 1700000000123,
          'sha1': _sha1,
        },
      ]);
    },
  );

  test('unknown size never creates a reusable zero-byte fingerprint', () async {
    respond = (_) async => [
      {..._record(), 'size': -1},
    ];
    final track = (await library.scanTree(Uri.parse(_tree))).single;
    expect(track.modifiedAt, 1700000000);
    expect(track.fileModifiedMicros, 0);
    await library.scanTree(Uri.parse(_tree), existingTracks: [track]);
    expect((calls.last.arguments as Map)['previous'], isEmpty);
  });

  test('identity uses opaque case sensitive document ID, not grant tree', () {
    final uri = Uri.parse(_document);
    final sameDocument = Uri.parse(
      'content://test.documents/tree/Other/document/Music%3ARoot%2FTrack.MP3',
    );
    expect(
      AndroidSafLibrary.stableIdForDocument(uri, 'Music:Root/Track.MP3'),
      AndroidSafLibrary.stableIdForDocument(
        sameDocument,
        'Music:Root/Track.MP3',
      ),
    );
    expect(
      AndroidSafLibrary.stableIdForDocument(uri, 'Music:Root/Track.MP3'),
      isNot(AndroidSafLibrary.stableIdForDocument(uri, 'Music:Root/track.mp3')),
    );
  });

  test('read failure after progress rejects the complete scan', () async {
    final pending = Completer<Object?>();
    respond = (_) => pending.future;
    final updates = <int>[];
    final scan = library.scanTree(
      Uri.parse(_tree),
      scanId: 'failure',
      onProgress: (scanned, _) => updates.add(scanned),
    );
    final rejected = expectLater(scan, throwsA(_safError('READ_FAILED')));
    await progress('failure', 10);
    pending.completeError(PlatformException(code: 'READ_FAILED'));
    await rejected;
    expect(updates, [10]);
  });

  test('pre-cancelled scan never invokes the native scanner', () async {
    await expectLater(
      library.scanTree(Uri.parse(_tree), isCancelled: () => true),
      throwsA(_safError('SCAN_CANCELLED')),
    );
    expect(calls, isEmpty);
  });

  test(
    'cancellation polling interrupts native IO and returns explicit code',
    () async {
      var cancelled = false;
      final pending = Completer<Object?>();
      final received = Completer<void>();
      respond = (call) async {
        if (call.method == 'scanTree') return pending.future;
        if (call.method == 'cancelScan') {
          if (!received.isCompleted) received.complete();
          if (!pending.isCompleted) {
            pending.completeError(PlatformException(code: 'SCAN_CANCELLED'));
          }
          return true;
        }
        return null;
      };
      final scan = library.scanTree(
        Uri.parse(_tree),
        scanId: 'cancel',
        isCancelled: () => cancelled,
      );
      final rejected = expectLater(scan, throwsA(_safError('SCAN_CANCELLED')));
      cancelled = true;
      await received.future.timeout(const Duration(seconds: 1));
      await rejected;
      final call = calls.firstWhere((call) => call.method == 'cancelScan');
      expect(call.arguments, {'scanId': 'cancel'});
    },
  );

  test(
    'late native success cannot commit after explicit cancellation',
    () async {
      final pending = Completer<Object?>();
      respond = (call) async =>
          call.method == 'scanTree' ? await pending.future : true;
      final scan = library.scanTree(Uri.parse(_tree), scanId: 'race');
      final rejected = expectLater(scan, throwsA(_safError('SCAN_CANCELLED')));
      expect(await library.cancelScan('race'), isTrue);
      pending.complete([_record()]);
      await rejected;
    },
  );

  test(
    'progress belongs only to the active scan and stops after cancellation',
    () async {
      final pending = Completer<Object?>();
      respond = (call) async =>
          call.method == 'scanTree' ? await pending.future : true;
      final updates = <int>[];
      final scan = library.scanTree(
        Uri.parse(_tree),
        scanId: 'active',
        onProgress: (scanned, _) => updates.add(scanned),
      );
      final rejected = expectLater(scan, throwsA(_safError('SCAN_CANCELLED')));
      await progress('unrelated', 20);
      await progress('active', 10);
      await library.cancelScan('active');
      await progress('active', 30);
      pending.complete([]);
      await rejected;
      expect(updates, [10]);
    },
  );

  test('active scan ID cannot be overwritten', () async {
    final pending = Completer<Object?>();
    respond = (_) => pending.future;
    final scan = library.scanTree(Uri.parse(_tree), scanId: 'same');
    await expectLater(
      library.scanTree(Uri.parse(_tree), scanId: 'same'),
      throwsA(_safError('SCAN_BUSY')),
    );
    pending.complete([]);
    expect(await scan, isEmpty);
  });

  test(
    'malformed and duplicate records fail instead of returning partial rows',
    () async {
      respond = (_) async => [
        _record(),
        {..._record(), 'sha1': ''},
      ];
      await expectLater(
        library.scanTree(Uri.parse(_tree)),
        throwsA(_safError('INVALID_RESPONSE')),
      );
      respond = (_) async => [_record(), _record()];
      await expectLater(
        library.scanTree(Uri.parse(_tree)),
        throwsA(_safError('INVALID_RESPONSE')),
      );
    },
  );

  test(
    'playback lease holds borrowed FD until one idempotent release',
    () async {
      respond = (call) async => call.method == 'openPlayback'
          ? {'leaseId': 'lease-1', 'uri': 'fd://52', 'seekable': true}
          : null;
      final lease = await library.openPlayback(Uri.parse(_document));
      expect(lease.uri.toString(), 'fd://52');
      expect(lease.seekable, isTrue);
      expect(calls.single.arguments, {'documentUri': _document});
      await lease.release();
      await lease.release();
      await library.dispose();
      expect(
        calls.where((call) => call.method == 'releasePlayback'),
        hasLength(1),
      );
      expect(calls.last.arguments, {'leaseId': 'lease-1'});
    },
  );

  test('invalid playback response releases the known native lease', () async {
    respond = (call) async => call.method == 'openPlayback'
        ? {'leaseId': 'bad', 'uri': 'file:///not-an-fd', 'seekable': false}
        : null;
    await expectLater(
      library.openPlayback(Uri.parse(_document)),
      throwsA(_safError('INVALID_RESPONSE')),
    );
    expect(calls.last.method, 'releasePlayback');
    expect(calls.last.arguments, {'leaseId': 'bad'});
  });

  test(
    'dispose cancels active scans, releases leases, and rejects new work',
    () async {
      final pending = Completer<Object?>();
      respond = (call) async {
        switch (call.method) {
          case 'openPlayback':
            return {'leaseId': 'live', 'uri': 'fd://53', 'seekable': false};
          case 'scanTree':
            return pending.future;
          case 'cancelScan':
            if (!pending.isCompleted) pending.complete([]);
            return true;
          default:
            return null;
        }
      };
      final lease = await library.openPlayback(Uri.parse(_document));
      expect(lease.seekable, isFalse);
      final scan = library.scanTree(Uri.parse(_tree), scanId: 'closing');
      final rejected = expectLater(scan, throwsA(_safError('SCAN_CANCELLED')));
      await library.dispose();
      await rejected;
      await lease.release();
      expect(calls.where((call) => call.method == 'cancelScan'), isNotEmpty);
      expect(
        calls.where((call) => call.method == 'releasePlayback'),
        hasLength(1),
      );
      await expectLater(library.persistedTrees(), throwsStateError);
    },
  );

  test('invalid input never invokes the native provider', () async {
    await expectLater(
      library.scanTree(Uri.file('/tmp/music')),
      throwsA(_safError('INVALID_URI')),
    );
    await expectLater(
      library.openPlayback(Uri.parse('https://example.com/song.mp3')),
      throwsA(_safError('INVALID_URI')),
    );
    expect(calls, isEmpty);
  });
}
