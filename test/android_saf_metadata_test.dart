import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/data/cloud_audio_metadata_reader.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(AndroidSafLibrary.channelName);
  const tree = 'content://provider/tree/Music';
  const document = '$tree/document/Music%2Ftest.flac';
  late Directory directory;
  late AndroidSafLibrary library;
  late Uint8List metadata;
  var bytesRead = 0;
  var sidecar = '';
  var failure = '';
  var cancel = false;
  Future<Object?> Function(MethodCall)? custom;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('saf-metadata-');
    metadata = _flac();
    bytesRead = 0;
    sidecar = '';
    failure = '';
    cancel = false;
    custom = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (custom != null) return custom!(call);
      if (call.method == 'scanTree') {
        return [
          {
            'uri': document,
            'documentId': 'Music/test.flac',
            'name': 'fallback.flac',
            'size': 128 * 1024 * 1024,
            'modifiedMillis': 1234000,
            'sha1': '0123456789abcdef0123456789abcdef01234567',
            'durationMillis': 10000,
            'lyrics': sidecar,
            'metadataLoaded': true,
          },
        ];
      }
      if (call.method == 'readDocumentRange') {
        if (failure.isNotEmpty) throw PlatformException(code: failure);
        final args = call.arguments as Map;
        expect(args['documentUri'], document);
        expect(args['expectedSize'], 128 * 1024 * 1024);
        expect(args['expectedModifiedMillis'], 1234000);
        final start = args['offset'] as int;
        final length = args['length'] as int;
        expect(length, lessThanOrEqualTo(8 * 1024 * 1024));
        final bytes = Uint8List(length);
        for (var i = 0; i < length && start + i < metadata.length; i++) {
          bytes[i] = metadata[start + i];
        }
        bytesRead += length;
        return bytes;
      }
      return true;
    });
    library = AndroidSafLibrary(
      cancellationPollInterval: const Duration(milliseconds: 5),
      snapshotReader: CloudAudioMetadataReader(cacheDirectory: directory),
    );
  });
  tearDown(() async {
    await library.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test(
    'SAF bounded metadata fills embedded lyrics without copying audio',
    () async {
      final track = (await library.scanTree(Uri.parse(tree))).single;
      expect(track.title, 'Embedded title');
      expect(track.lyrics, '[00:01.00]Embedded lyric');
      expect(track.filePath, document);
      expect(track.duration, const Duration(seconds: 10));
      expect(track.sampleRate, 44100);
      expect(bytesRead, 64 * 1024);
      expect(
        await directory
            .list()
            .where((file) => file.path.endsWith('.json'))
            .length,
        0,
      );
      expect(
        await directory
            .list()
            .where((file) => file.path.contains('metadata-probe'))
            .length,
        0,
      );
    },
  );
  test(
    'explicit sidecar lyrics retain precedence over embedded lyrics',
    () async {
      sidecar = '[00:02.00]Sidecar lyric';
      expect((await library.scanTree(Uri.parse(tree))).single.lyrics, sidecar);
    },
  );
  test('nonseekable metadata falls back to native tags', () async {
    failure = 'NOT_SEEKABLE';
    final track = (await library.scanTree(Uri.parse(tree))).single;
    expect(track.title, 'fallback');
    expect(track.duration, const Duration(seconds: 10));
  });
  test(
    'permission loss during metadata read fails the complete scan',
    () async {
      failure = 'GRANT_DENIED';
      await expectLater(
        library.scanTree(Uri.parse(tree)),
        throwsA(
          isA<AndroidSafException>().having(
            (e) => e.needsAuthorization,
            'authorization',
            isTrue,
          ),
        ),
      );
    },
  );
  test('a changed source during metadata probing cannot produce stale fingerprints', () async {
    failure = 'SOURCE_CHANGED';
    await expectLater(
      library.scanTree(Uri.parse(tree)),
      throwsA(
        isA<AndroidSafException>().having(
          (e) => e.code,
          'code',
          'SOURCE_CHANGED',
        ),
      ),
    );
  });
  test('metadata cancellation aborts an in-flight provider range', () async {
    final read = Completer<Object?>();
    final started = Completer<void>();
    custom = (call) async {
      if (call.method == 'scanTree') {
        return [
          {
            'uri': document,
            'documentId': 'Music/test.flac',
            'name': 'test.flac',
            'size': 128 * 1024 * 1024,
            'sha1': '0123456789abcdef0123456789abcdef01234567',
          },
        ];
      }
      if (call.method == 'readDocumentRange') {
        started.complete();
        return read.future;
      }
      if (call.method == 'cancelScan' && !read.isCompleted) {
        read.completeError(PlatformException(code: 'READ_CANCELLED'));
      }
      return true;
    };
    final scan = library.scanTree(Uri.parse(tree), isCancelled: () => cancel);
    final expectation = expectLater(
      scan,
      throwsA(
        isA<AndroidSafException>().having(
          (e) => e.isCancelled,
          'cancelled',
          isTrue,
        ),
      ),
    );
    await started.future;
    cancel = true;
    await expectation.timeout(const Duration(seconds: 2));
  });
}

Uint8List _flac() {
  final info = Uint8List(34);
  ByteData.sublistView(info)
      .setUint64(10, (44100 << 44) | (1 << 41) | (15 << 36) | 441000);
  final comments = [
    'TITLE=Embedded title',
    'LYRICS=[00:01.00]Embedded lyric',
  ].map(utf8.encode).toList();
  final vorbis = BytesBuilder();
  void little(int value) => vorbis.add(
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
  );
  little(0);
  little(comments.length);
  for (final comment in comments) {
    little(comment.length);
    vorbis.add(comment);
  }
  List<int> block(int type, List<int> bytes) => [
    type,
    (bytes.length >> 16) & 255,
    (bytes.length >> 8) & 255,
    bytes.length & 255,
    ...bytes,
  ];
  return Uint8List.fromList([
    ...ascii.encode('fLaC'),
    ...block(0, info),
    ...block(0x84, vorbis.takeBytes()),
  ]);
}
