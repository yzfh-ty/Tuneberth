import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_audio_open.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';

const _openChannel = MethodChannel(AndroidAudioOpen.channelName);
const _safChannel = MethodChannel(AndroidSafLibrary.channelName);
const _codec = StandardMethodCodec();
const _content = 'content://media/external/audio/media/42';
const _document = 'content://test.documents/document/Music%3A42';
const _file = 'file:///storage/emulated/0/Music/An%20Audio.flac';

Map<String, Object?> _request(
  String id, {
  List<String> uris = const [_content],
  List<String> persisted = const [],
  String action = 'android.intent.action.VIEW',
}) => {'id': id, 'action': action, 'uris': uris, 'persistedUris': persisted};

Map<String, Object?> _metadata({
  String uri = _document,
  String documentId = 'Music:42',
  bool persisted = true,
  bool seekable = true,
}) => {
  'uri': uri,
  'documentId': documentId,
  'name': 'Artist - A song.FLAC',
  'size': 4096,
  'modifiedMillis': 1700000000123,
  'title': 'Tagged song',
  'artist': 'Tagged artist',
  'album': 'Album',
  'durationMillis': 61000,
  'metadataLoaded': true,
  'persistedRead': persisted,
  'seekable': seekable,
};

Future<void> _turn() => Future<void>.delayed(Duration.zero);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AndroidAudioOpen opener;
  late AndroidSafLibrary saf;
  late List<MethodCall> openCalls;
  late List<MethodCall> safCalls;
  late List<Object?> pending;
  late Future<Object?> Function(MethodCall) openResponse;
  late Future<Object?> Function(MethodCall) safResponse;
  late List<StreamSubscription<Object?>> subscriptions;

  Future<void> wake([
    String method = 'pendingChanged',
    Object? arguments,
  ]) async {
    final done = Completer<void>();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      AndroidAudioOpen.channelName,
      _codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) => done.complete(),
    );
    await done.future;
  }

  setUp(() {
    openCalls = [];
    safCalls = [];
    pending = [];
    subscriptions = [];
    openResponse = (call) async {
      if (call.method == 'pendingRequests') return List<Object?>.of(pending);
      if (call.method == 'acknowledgeRequest') {
        pending.removeWhere(
          (raw) => raw is Map && raw['id'] == (call.arguments as Map)['id'],
        );
        return null;
      }
      if (call.method == 'pickAudioFiles') return false;
      return null;
    };
    safResponse = (call) async => switch (call.method) {
      'readDocument' => _metadata(),
      'openPlayback' => {
        'leaseId': 'player-lease',
        'uri': 'fd://42',
        'seekable': true,
      },
      _ => null,
    };
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_openChannel, (
      call,
    ) {
      openCalls.add(call);
      return openResponse(call);
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_safChannel, (
      call,
    ) {
      safCalls.add(call);
      return safResponse(call);
    });
    opener = AndroidAudioOpen();
    saf = AndroidSafLibrary();
  });

  tearDown(() async {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    await opener.dispose();
    await saf.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_openChannel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_safChannel, null);
  });

  List<AndroidAudioOpenRequest> listen({List<Object>? errors}) {
    final values = <AndroidAudioOpenRequest>[];
    subscriptions.add(
      opener.requests.listen(
        values.add,
        onError: (Object error) {
          errors?.add(error);
        },
      ),
    );
    return values;
  }

  test(
    'cold requests are buffered when initialize precedes the app listener',
    () async {
      pending = [_request('cold')];
      final first = opener.initialize();
      expect(identical(first, opener.initialize()), isTrue);
      await first;
      final values = listen();
      await _turn();
      expect(values.single.id, 'cold');
      expect(values.single.uris, [Uri.parse(_content)]);
      expect(pending, hasLength(1));
      expect(openCalls.map((call) => call.method), ['pendingRequests']);
      await opener.acknowledge('cold');
      expect(pending, isEmpty);
    },
  );

  test('warm wake-ups before initialization retain the native inbox', () async {
    pending = [_request('warm-before-init')];
    await wake();
    expect(openCalls, isEmpty);
    final values = listen();
    await opener.initialize();
    await _turn();
    expect(values.single.id, 'warm-before-init');
  });

  test('a warm event arriving during cold pull triggers a second pull without duplicates', () async {
    final firstSnapshot = Completer<Object?>();
    var reads = 0;
    openResponse = (call) async {
      if (call.method == 'pendingRequests' && ++reads == 1) {
        return firstSnapshot.future;
      }
      return [_request('cold'), _request('warm')];
    };
    final values = listen();
    final initializing = opener.initialize();
    await _turn();
    final warming = wake();
    firstSnapshot.complete([_request('cold')]);
    await Future.wait([initializing, warming]);
    await _turn();
    expect(reads, 2);
    expect(values.map((request) => request.id), ['cold', 'warm']);
  });

  test('repeated warm pulls and a stale acknowledged snapshot cannot replay a request', () async {
    pending = [_request('one')];
    final values = listen();
    await opener.initialize();
    await wake();
    await wake();
    await _turn();
    expect(values, hasLength(1));
    await opener.acknowledge('one');
    pending = [_request('one')];
    await wake();
    await _turn();
    expect(values, hasLength(1));
  });

  test(
    'explicitly opening the same URI again uses a new delivery ID',
    () async {
      pending = [_request('first')];
      final values = listen();
      await opener.initialize();
      await opener.acknowledge('first');
      pending = [_request('second')];
      await wake();
      await _turn();
      expect(values.map((request) => request.id), ['first', 'second']);
      expect(values.first.uris, values.last.uris);
    },
  );

  test('a replacement Dart engine claims retained unacknowledged requests but never acknowledged ones', () async {
    pending = [_request('retained')];
    final first = listen();
    await opener.initialize();
    await _turn();
    expect(first.map((request) => request.id), ['retained']);
    await opener.dispose();

    opener = AndroidAudioOpen();
    final replacement = listen();
    await opener.initialize();
    await wake();
    await _turn();
    expect(replacement.map((request) => request.id), ['retained']);
    await opener.acknowledge('retained');
    await opener.dispose();

    opener = AndroidAudioOpen();
    final afterAcknowledgement = listen();
    await opener.initialize();
    await wake();
    await _turn();
    expect(afterAcknowledgement, isEmpty);
    expect(pending, isEmpty);
  });

  test(
    'SEND_MULTIPLE keeps URI order and exposes temporary grant boundaries',
    () async {
      pending = [
        _request(
          'multiple',
          action: 'android.intent.action.SEND_MULTIPLE',
          uris: [_content, _document, _content, _file],
          persisted: [_document],
        ),
      ];
      final values = listen();
      await opener.initialize();
      await _turn();
      expect(values.single.uris.map((uri) => uri.toString()), [
        _content,
        _document,
        _file,
      ]);
      expect(values.single.persistedUris, {Uri.parse(_document)});
      expect(values.single.hasTemporaryContentPermission, isTrue);
    },
  );

  test('document picker delivery shares the intent inbox and dismissal creates no request', () async {
    final values = listen();
    await opener.initialize();
    expect(await opener.pickAudioFiles(), isFalse);
    final previous = openCalls
        .where((call) => call.method == 'pendingRequests')
        .length;
    openResponse = (call) async {
      if (call.method == 'pickAudioFiles') {
        pending = [
          _request('picked', action: 'OPEN_DOCUMENT', persisted: [_content]),
        ];
        return true;
      }
      return pending;
    };
    expect(await opener.pickAudioFiles(), isTrue);
    await _turn();
    expect(values.single.id, 'picked');
    expect(values.single.hasTemporaryContentPermission, isFalse);
    expect(
      openCalls.where((call) => call.method == 'pendingRequests').length,
      previous + 1,
    );
  });

  test(
    'warm pull errors are safe stream errors and can recover on a later pull',
    () async {
      final errors = <Object>[];
      final values = listen(errors: errors);
      await opener.initialize();
      openResponse = (_) async => throw PlatformException(
        code: 'READ_FAILED',
        message: 'content://private/secret?token=secret',
      );
      await wake();
      await _turn();
      expect(errors.single, isA<AndroidAudioOpenException>());
      expect(errors.single.toString(), isNot(contains('token=secret')));
      openResponse = (_) async => [_request('recovered')];
      await wake();
      await _turn();
      expect(values.single.id, 'recovered');
    },
  );

  test('failed acknowledgement retains delivery identity and does not repeat playback', () async {
    pending = [_request('ack')];
    final values = listen();
    await opener.initialize();
    openResponse = (call) async {
      if (call.method == 'acknowledgeRequest') {
        throw PlatformException(code: 'ACK_FAILED', message: 'private path');
      }
      return pending;
    };
    await expectLater(
      opener.acknowledge('ack'),
      throwsA(isA<AndroidAudioOpenException>()),
    );
    await wake();
    await _turn();
    expect(values, hasLength(1));
    expect(pending, hasLength(1));
  });

  test(
    'refresh retries a failed receipt without redelivering handled audio',
    () async {
      pending = [_request('ack-retry')];
      final values = listen();
      await opener.initialize();
      final healthy = openResponse;
      openResponse = (call) async {
        if (call.method == 'acknowledgeRequest') {
          throw PlatformException(code: 'INBOX_WRITE_FAILED');
        }
        return healthy(call);
      };
      await expectLater(
        opener.acknowledge('ack-retry'),
        throwsA(isA<AndroidAudioOpenException>()),
      );
      // A failed retry must not block new requests in the same snapshot.
      pending.add(_request('fresh'));
      await opener.refresh();
      await _turn();
      expect(values.map((request) => request.id), ['ack-retry', 'fresh']);
      openResponse = healthy;
      await opener.refresh();
      await _turn();
      expect(values, hasLength(2));
      expect((pending.single as Map)['id'], 'fresh');
      expect(
        openCalls.where((call) => call.method == 'acknowledgeRequest'),
        hasLength(3),
      );
    },
  );

  test('concurrent acknowledgements share one durable write', () async {
    pending = [_request('one-write')];
    listen();
    await opener.initialize();
    final receipt = Completer<Object?>();
    final healthy = openResponse;
    openResponse = (call) =>
        call.method == 'acknowledgeRequest' ? receipt.future : healthy(call);
    final first = opener.acknowledge('one-write');
    final second = opener.acknowledge('one-write');
    expect(identical(first, second), isTrue);
    receipt.complete(null);
    await Future.wait([first, second]);
    expect(
      openCalls.where((call) => call.method == 'acknowledgeRequest'),
      hasLength(1),
    );
  });

  test(
    'journal recovery is explicit and malformed recovery state is rejected',
    () async {
      pending = [
        {..._request('recovered'), 'recovered': true},
      ];
      final values = listen();
      await opener.initialize();
      await _turn();
      expect(values.single.recovered, isTrue);
      pending = [
        {..._request('malformed'), 'recovered': 'true'},
      ];
      await expectLater(
        opener.refresh(),
        throwsA(isA<AndroidAudioOpenException>()),
      );
      expect(values, hasLength(1));
    },
  );

  test(
    'duplicate delivery IDs invalidate the complete inbox snapshot',
    () async {
      pending = [_request('duplicate'), _request('duplicate')];
      final values = listen();
      await expectLater(
        opener.initialize(),
        throwsA(isA<AndroidAudioOpenException>()),
      );
      await _turn();
      expect(values, isEmpty);
    },
  );

  test(
    'a restored picker rejection is visible before initialization',
    () async {
      final errors = <Object>[];
      await wake('inboxFailure', 'INBOX_FULL');
      listen(errors: errors);
      await opener.initialize();
      await _turn();
      expect(errors.single, isA<AndroidAudioOpenException>());
      expect(errors.single.toString(), contains('这次选择未接收'));
    },
  );

  test('picker storage failure follows the in-flight inbox snapshot', () async {
    final response = Completer<Object?>();
    openResponse = (_) => response.future;
    final errors = <Object>[];
    final values = listen(errors: errors);
    final initialization = opener.initialize();
    final notice = wake('inboxFailure', 'INBOX_WRITE_FAILED');
    await _turn();
    expect(errors, isEmpty);
    response.complete([_request('retained')]);
    await Future.wait([initialization, notice]);
    await _turn();
    expect(values.single.id, 'retained');
    expect(errors.single.toString(), contains('重新选择'));
  });

  for (final uri in [
    'https://example.com/song.mp3',
    'ftp://server/song.mp3',
    'fd://42',
    'content:///song.mp3',
    'content://user@provider/song.mp3',
    'file://server/share/song.mp3',
    'file:///song.mp3?query=1',
    'content://provider/song.mp3#fragment',
  ]) {
    test('inbox rejects nonlocal or ambiguous URI $uri', () async {
      pending = [
        _request('bad', uris: [uri]),
      ];
      final values = listen();
      await expectLater(
        opener.initialize(),
        throwsA(isA<AndroidAudioOpenException>()),
      );
      await _turn();
      expect(values, isEmpty);
      expect(pending, hasLength(1));
    });
  }

  test(
    'a malformed later inbox record does not emit a partial batch',
    () async {
      pending = [
        _request('valid'),
        _request('bad', persisted: [_document]),
      ];
      final values = listen();
      await expectLater(
        opener.initialize(),
        throwsA(isA<AndroidAudioOpenException>()),
      );
      await _turn();
      expect(values, isEmpty);
    },
  );

  test('dispose without a listener closes a buffered inbox without acknowledging it', () async {
    pending = [_request('not-consumed')];
    await opener.initialize();
    await opener.dispose();
    expect(pending, hasLength(1));
    expect(
      openCalls.any((call) => call.method == 'acknowledgeRequest'),
      isFalse,
    );
    expect(() => opener.initialize(), throwsStateError);
  });

  test('late native pull completion after dispose never delivers or acknowledges audio', () async {
    final response = Completer<Object?>();
    openResponse = (_) => response.future;
    final values = listen();
    final initialization = opener.initialize();
    final disposing = opener.dispose();
    response.complete([_request('late')]);
    await Future.wait([initialization, disposing]);
    expect(values, isEmpty);
    expect(
      openCalls.any((call) => call.method == 'acknowledgeRequest'),
      isFalse,
    );
  });

  test('readDocument preserves scanner document identity without hashing the complete audio', () async {
    final document = await saf.readDocument(Uri.parse(_document));
    expect(
      document.track.id,
      AndroidSafLibrary.stableIdForDocument(Uri.parse(_document), 'Music:42'),
    );
    expect(document.track.filePath, _document);
    expect(document.track.sha1, isEmpty);
    expect(document.track.title, 'Tagged song');
    expect(document.track.artist, 'Tagged artist');
    expect(document.track.duration, const Duration(seconds: 61));
    expect(document.persistedRead, isTrue);
    expect(document.needsReopen, isFalse);
    expect(safCalls.map((call) => call.method), ['readDocument']);
  });

  test('ordinary FileProvider content remains opaque and a temporary grant is not durable', () async {
    safResponse = (_) async => _metadata(
      uri: _content,
      documentId: '',
      persisted: false,
      seekable: false,
    );
    final a = await saf.readDocument(Uri.parse(_content));
    final b = await saf.readDocument(Uri.parse(_content));
    expect(a.track.id, b.track.id);
    expect(a.track.id, startsWith('local:saf:opaque:'));
    expect(a.track.filePath, _content);
    expect(a.persistedRead, isFalse);
    expect(a.needsReopen, isTrue);
    expect(a.seekable, isFalse);
  });

  test('a verified local file URI maps to a real local path and durable local access', () async {
    safResponse = (_) async => _metadata(uri: _file, documentId: '');
    final value = await saf.readDocument(Uri.parse(_file));
    expect(value.track.filePath, '/storage/emulated/0/Music/An Audio.flac');
    expect(
      value.track.id,
      LocalLibraryScanner.stableIdForPath(value.track.filePath, windows: false),
    );
    expect(value.persistedRead, isTrue);
    expect(value.needsReopen, isFalse);
  });

  test(
    'file URI aliases use the same normalized POSIX identity as scanning',
    () async {
      final uri = Uri.parse(
        'file://localhost/storage/Music/../Music/Song.flac',
      );
      safResponse = (_) async => _metadata(uri: uri.toString(), documentId: '');
      final value = await saf.readDocument(uri);
      expect(
        value.track.id,
        LocalLibraryScanner.stableIdForPath(
          '/storage/Music/Song.flac',
          windows: false,
        ),
      );
    },
  );

  test('a supported native MIME hint imports extensionless provider audio without renaming it', () async {
    safResponse = (_) async => {
      ..._metadata(),
      'name': 'Audio recording',
      'mimeType': 'audio/mpeg',
      'extensionHint': 'mp3',
    };
    final value = await saf.readDocument(Uri.parse(_document));
    expect(value.track.fileName, 'Audio recording');
    expect(value.track.extension, 'mp3');
  });

  test(
    'unknown MIME hints remain unsupported and a known name keeps its format',
    () async {
      safResponse = (_) async => {
        ..._metadata(),
        'name': 'Audio recording',
        'mimeType': 'audio/x-unknown',
        'extensionHint': 'executable',
      };
      final unknown = await saf.readDocument(Uri.parse(_document));
      expect(unknown.track.extension, isEmpty);
      safResponse = (_) async => {..._metadata(), 'extensionHint': 'mp3'};
      final named = await saf.readDocument(Uri.parse(_document));
      expect(named.track.extension, 'flac');
    },
  );

  for (final variant in ['requests', 'batch', 'total', 'uri']) {
    test(
      'rejects an oversized native $variant inbox before emitting a partial batch',
      () async {
        final uris = List.generate(
          257,
          (index) => 'content://media/audio/$index',
        );
        pending = switch (variant) {
          'requests' => List.generate(
            65,
            (index) => _request('request-$index'),
          ),
          'batch' => [_request('batch', uris: uris)],
          'total' => [
            _request('first', uris: uris.take(256).toList()),
            _request('last'),
          ],
          _ => [
            _request('valid'),
            _request('long', uris: ['content://media/${'a' * 16384}']),
          ],
        };
        final values = listen();
        await expectLater(
          opener.initialize(),
          throwsA(isA<AndroidAudioOpenException>()),
        );
        await _turn();
        expect(values, isEmpty);
        expect(
          openCalls.where((call) => call.method == 'acknowledgeRequest'),
          isEmpty,
        );
      },
    );
  }

  test(
    'the complete native inbox capacity is accepted without truncation',
    () async {
      pending = List.generate(
        64,
        (request) => _request(
          'request-$request',
          uris: List.generate(
            4,
            (index) => 'content://media/audio/${request * 4 + index}',
          ),
        ),
      );
      final values = listen();
      await opener.initialize();
      await _turn();
      expect(values, hasLength(64));
      expect(
        values.fold(0, (count, request) => count + request.uris.length),
        256,
      );
    },
  );

  test(
    'single-document permission errors never echo provider URLs or raw paths',
    () async {
      safResponse = (_) async => throw PlatformException(
        code: 'GRANT_DENIED',
        message: 'content://private/secret?token=secret',
      );
      await expectLater(
        saf.readDocument(Uri.parse(_content)),
        throwsA(
          isA<AndroidSafException>()
              .having(
                (error) => error.needsAuthorization,
                'needsAuthorization',
                isTrue,
              )
              .having(
                (error) => error.message,
                'safe message',
                isNot(contains('secret')),
              ),
        ),
      );
    },
  );

  test(
    'readDocument rejects redirects and malformed durability assertions',
    () async {
      safResponse = (_) async => _metadata(uri: _content);
      await expectLater(
        saf.readDocument(Uri.parse(_document)),
        throwsA(isA<AndroidSafException>()),
      );
      safResponse = (_) async => {..._metadata(), 'persistedRead': 'true'};
      await expectLater(
        saf.readDocument(Uri.parse(_document)),
        throwsA(isA<AndroidSafException>()),
      );
    },
  );

  test(
    'metadata access does not release or replace the current player descriptor',
    () async {
      final lease = await saf.openPlayback(Uri.parse(_content));
      safResponse = (call) async {
        if (call.method == 'readDocument') return _metadata();
        return null;
      };
      await saf.readDocument(Uri.parse(_document));
      expect(lease.uri.toString(), 'fd://42');
      expect(
        safCalls.where((call) => call.method == 'releasePlayback'),
        isEmpty,
      );
      await lease.release();
      await lease.release();
      expect(
        safCalls.where((call) => call.method == 'releasePlayback'),
        hasLength(1),
      );
    },
  );

  test(
    'readDocument validates local schemes before invoking the platform',
    () async {
      await expectLater(
        saf.readDocument(Uri.parse('https://example.com/audio.flac')),
        throwsA(isA<AndroidSafException>()),
      );
      expect(safCalls, isEmpty);
    },
  );
}
