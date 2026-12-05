import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/owner/owner_gateway.dart';
import 'package:tuneberth/core/owner/owner_model_codec.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _a = MusicTrack(
  id: '115:a',
  sourceId: 'a',
  sourceType: MusicSourceType.cloud115,
  title: 'A',
  pickCode: 'pick-a',
);
const _b = MusicTrack(
  id: '115:b',
  sourceId: 'b',
  sourceType: MusicSourceType.cloud115,
  title: 'B',
  pickCode: 'pick-b',
);

void main() {
  late _Gateway gateway;
  late OwnerGatewayHandler handler;
  late _Rpc rpc;
  late OwnerGatewayFacade facade;
  var epoch = 0;

  setUp(() {
    epoch = 0;
    gateway = _Gateway();
    handler = OwnerGatewayHandler(gateway: gateway);
    rpc = _Rpc(handler);
    facade = OwnerGatewayFacade(rpc: rpc, sessionEpoch: () => epoch);
  });

  tearDown(() async {
    facade.dispose();
    await rpc.close();
  });

  test(
    'synchronous registration reaches owner before immediate resolve',
    () async {
      facade.registerKnownTrack(_a);
      final source = await facade.resolvePlayback(_a.id);
      expect(source.uri.path, '/pick-a');
      expect(gateway.operations, ['register:115:a', 'resolve:115:a']);
      expect(rpc.calls, ['gateway.register', 'gateway.resolve']);
    },
  );

  test('invalidation is applied before the next resolve', () async {
    facade.registerKnownTrack(_a);
    await facade.resolvePlayback(_a.id);
    expect(gateway.cache, isNotEmpty);
    facade.invalidateDownloadCache(_a.id);
    await facade.resolvePlayback(_a.id);
    expect(gateway.operations, [
      'register:115:a',
      'resolve:115:a',
      'invalidate:115:a',
      'resolve:115:a',
    ]);
    expect(gateway.resolveExecutions, 2);
  });

  test(
    'new boot re-registers only the cached identity needed by resolve',
    () async {
      facade.registerKnownTrack(_a);
      facade.registerKnownTrack(_b);
      await facade.resolvePlayback(_a.id);
      gateway.known.clear();
      gateway.cache.clear();
      rpc.onEnsure = () async => rpc.bootId = 'new-boot';
      final source = await facade.resolvePlayback(_a.id);
      expect(source.uri.path, '/pick-a');
      expect(gateway.operations, [
        'register:115:a',
        'register:115:b',
        'resolve:115:a',
        'register:115:a',
        'resolve:115:a',
      ]);
      expect(gateway.known.keys, ['115:a']);
    },
  );

  test('getTrack also restores its cached registration after attach', () async {
    facade.registerKnownTrack(_b);
    await facade.resolvePlayback(_b.id);
    gateway.known.clear();
    gateway.cache.clear();
    gateway.requireKnownForGet = true;
    rpc.onEnsure = () async => rpc.bootId = 'new-boot';
    expect((await facade.getTrack(_b.id)).title, 'B');
    expect(gateway.known.keys, ['115:b']);
  });

  test('same-boot account change clears previous registration cache', () async {
    facade.registerKnownTrack(_a);
    await facade.resolvePlayback(_a.id);
    gateway.known.clear();
    gateway.cache.clear();
    epoch++;
    await facade.resolvePlayback(_a.id, pickCode: 'new-account');
    expect(gateway.known, isEmpty);
    expect(gateway.operations, [
      'register:115:a',
      'resolve:115:a',
      'resolve:115:a',
    ]);
  });

  test('account revocation while waiting for attach starts no query', () async {
    final ready = Completer<void>();
    final started = Completer<void>();
    rpc.onEnsure = () async {
      started.complete();
      await ready.future;
    };
    final operation = facade.listTracks('0');
    final expectation = expectLater(operation, throwsA(_cancelled));
    await started.future;
    epoch++;
    ready.complete();
    await expectation;
    expect(rpc.calls, isEmpty);
    expect(gateway.operations, isEmpty);
  });

  test(
    'folders, tracks and enrichment preserve order and repeated identities',
    () async {
      gateway.tracks = [_b, _a, _b];
      final tracks = await facade.listTracks('');
      expect(tracks.map((track) => track.id), ['115:b', '115:a', '115:b']);
      expect(gateway.lastDirectory, '0');
      final folders = await facade.listFolders('12');
      expect(folders.map((folder) => folder.id), ['folder']);
      expect((await facade.getTrack('115:a')).title, 'A');
      final enriched = await facade.enrichTracks([_b, _a, _b]);
      expect(enriched.map((track) => track.id), ['115:b', '115:a', '115:b']);
      expect(enriched.map((track) => track.title), [
        'B enriched',
        'A enriched',
        'B enriched',
      ]);
      expect((await facade.enrichTrack(_a)).title, 'A enriched');
    },
  );

  test('scan and enrichment progress cross only their own call', () async {
    final scanProgress = <(int, int)>[];
    final enrichmentProgress = <(int, int)>[];
    await facade.listTracksWithProgress(
      '12',
      onProgress: (a, b) => scanProgress.add((a, b)),
    );
    await facade.enrichTracks([
      _a,
      _b,
    ], onProgress: (a, b) => enrichmentProgress.add((a, b)));
    expect(scanProgress, [(1, 2)]);
    expect(enrichmentProgress, [(1, 2), (2, 2)]);
  });

  test('cancellation before a call sends no network work', () async {
    await expectLater(
      facade.listTracksWithProgress('0', isCancelled: () => true),
      throwsA(_cancelled),
    );
    expect(rpc.calls, isEmpty);
    expect(gateway.operations, isEmpty);
  });

  test('cancellation during a real pending handler suppresses late progress and result', () async {
    gateway.listGate = Completer<void>();
    var cancelled = false;
    final progress = <(int, int)>[];
    final operation = facade.listTracksWithProgress(
      '0',
      isCancelled: () => cancelled,
      onProgress: (a, b) => progress.add((a, b)),
    );
    final expectation = expectLater(operation, throwsA(_cancelled));
    await gateway.listStarted.future;
    cancelled = true;
    gateway.emitScanProgress!(2, 3);
    gateway.listGate!.complete();
    await expectation;
    expect(progress, isEmpty);
    expect(gateway.sawCancellation, isTrue);
  });

  test(
    'owner session replacement rejects an otherwise successful old result',
    () async {
      gateway.listGate = Completer<void>();
      final operation = facade.listTracks('0');
      final expectation = expectLater(operation, throwsA(_cancelled));
      await gateway.listStarted.future;
      gateway.epoch++;
      gateway.listGate!.complete();
      await expectation;
    },
  );

  test('UI epoch replacement rejects old response even if owner has not observed it', () async {
    gateway.listGate = Completer<void>();
    final operation = facade.listTracks('0');
    final expectation = expectLater(operation, throwsA(_cancelled));
    await gateway.listStarted.future;
    epoch++;
    gateway.listGate!.complete();
    await expectation;
  });

  test('boot replacement rejects old response and stale progress', () async {
    gateway.listGate = Completer<void>();
    final progress = <(int, int)>[];
    final operation = facade.listTracksWithProgress(
      '0',
      onProgress: (a, b) => progress.add((a, b)),
    );
    final expectation = expectLater(operation, throwsA(_cancelled));
    await gateway.listStarted.future;
    rpc.bootId = 'new-boot';
    gateway.emitScanProgress!(3, 4);
    gateway.listGate!.complete();
    await expectation;
    expect(progress, isEmpty);
  });

  test('long queries do not queue later independent cloud work', () async {
    gateway.listGate = Completer<void>();
    final scan = facade.listTracks('0');
    await gateway.listStarted.future;
    facade.registerKnownTrack(_a);
    final source = await facade.resolvePlayback(_a.id);
    expect(source.trackId, _a.id);
    expect(gateway.listGate!.isCompleted, isFalse);
    gateway.listGate!.complete();
    await scan;
  });

  test(
    'typed remote cloud failures keep their existing classification',
    () async {
      const failure = Open115Exception(
        kind: Open115ErrorKind.rateLimited,
        message: '稍后重试',
        code: 429,
        httpStatus: 429,
      );
      gateway.resolveFailure = failure;
      await expectLater(
        facade.resolvePlayback(_a.id, pickCode: _a.pickCode),
        throwsA(same(failure)),
      );
      expect(gateway.resolveExecutions, 1);
    },
  );

  test('enrichment cannot reorder or replace stable identities', () async {
    gateway.reverseEnrichment = true;
    await expectLater(
      facade.enrichTracks([_a, _b]),
      throwsA(isA<OwnerProtocolException>()),
    );
  });

  test('malformed command payload never reaches the gateway', () async {
    for (final command in [
      ('gateway.invalidate', <String, Object?>{'trackId': 3}),
      (
        'gateway.resolve',
        <String, Object?>{
          'trackId': _a.id,
          'pickCode': null,
          'forceRefresh': 1,
        },
      ),
      (
        'gateway.listTracks',
        <String, Object?>{'directoryId': '0', 'extra': true},
      ),
    ]) {
      await expectLater(
        handler.handle(command.$1, command.$2, _context()),
        throwsA(isA<OwnerProtocolException>()),
      );
    }
    expect(gateway.operations, isEmpty);
  });

  test(
    'facade disposal only revokes local work without closing owner',
    () async {
      facade.dispose();
      expect(rpc.isClosed, isFalse);
      expect(
        () => facade.registerKnownTrack(_a),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await expectLater(
        facade.getTrack(_a.id),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(gateway.disposeCalls, 0);
    },
  );

  test('a response with a mismatching playback identity is rejected', () async {
    gateway.wrongSourceIdentity = true;
    await expectLater(
      facade.resolvePlayback(_a.id, pickCode: _a.pickCode),
      throwsA(isA<OwnerProtocolException>()),
    );
  });
}

final _cancelled = isA<Open115Exception>().having(
  (value) => value.kind,
  'kind',
  Open115ErrorKind.cancelled,
);

OwnerCallContext _context() => OwnerCallContext(
  connectionId: 'connection',
  requestId: 1,
  isCancelled: () => false,
  progress: (_) {},
);

class _Rpc implements OwnerRpc, OwnerRpcReady {
  _Rpc(this.handler);
  final OwnerRpcHandler handler;
  final _events = StreamController<OwnerRpcEvent>.broadcast(sync: true);
  final pendingDirectives = <(String, Map<String, Object?>)>[];
  final calls = <String>[];
  int _requestId = 0;
  Future<void> Function()? onEnsure;
  @override
  String bootId = 'boot';
  @override
  bool isClosed = false;
  @override
  Stream<OwnerRpcEvent> get events => _events.stream;

  @override
  Future<void> ensureConnected() async => onEnsure?.call();

  @override
  void directive(String operation, Map<String, Object?> payload) {
    pendingDirectives.add((operation, payload));
  }

  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    for (final directive in pendingDirectives.toList()) {
      pendingDirectives.remove(directive);
      calls.add(directive.$1);
      await handler.handle(directive.$1, directive.$2, _context());
    }
    calls.add(operation);
    final response = await handler.handle(
      operation,
      _copy(payload),
      OwnerCallContext(
        connectionId: 'connection',
        requestId: ++_requestId,
        isCancelled: isCancelled ?? () => false,
        progress: (value) => onProgress?.call(_copy(value)),
      ),
    );
    return _copy(response);
  }

  Future<void> close() async {
    isClosed = true;
    await _events.close();
  }
}

Map<String, Object?> _copy(Map<String, Object?> value) =>
    OwnerModelCodec.object(jsonDecode(jsonEncode(value)));

class _Gateway implements Cloud115Gateway {
  int epoch = 0;
  int disposeCalls = 0;
  int resolveExecutions = 0;
  bool reverseEnrichment = false;
  bool wrongSourceIdentity = false;
  bool requireKnownForGet = false;
  final known = <String, MusicTrack>{};
  final cache = <String, PlaybackSource>{};
  final operations = <String>[];
  List<MusicTrack> tracks = [_a, _b];
  String? lastDirectory;
  Completer<void>? listGate;
  final listStarted = Completer<void>();
  void Function(int, int)? emitScanProgress;
  bool sawCancellation = false;
  Object? resolveFailure;

  @override
  int get sessionEpoch => epoch;
  @override
  void registerKnownTrack(MusicTrack track) {
    operations.add('register:${track.id}');
    known[track.id] = track;
  }

  @override
  void invalidateDownloadCache([String? trackId]) {
    operations.add('invalidate:$trackId');
    trackId == null ? cache.clear() : cache.remove(trackId);
  }

  @override
  Future<List<MusicTrack>> listTracks(String directoryId) =>
      listTracksWithProgress(directoryId);
  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    operations.add('list:$directoryId');
    lastDirectory = directoryId;
    emitScanProgress = onProgress;
    if (!listStarted.isCompleted) listStarted.complete();
    if (listGate != null) await listGate!.future;
    sawCancellation = isCancelled?.call() ?? false;
    onProgress?.call(1, tracks.length);
    return tracks;
  }

  @override
  Future<List<CloudFolder>> listFolders(String parentId) async => [
    CloudFolder(id: 'folder', parentId: parentId, name: '音乐'),
  ];
  @override
  Future<MusicTrack> getTrack(String trackId) async {
    if (requireKnownForGet && !known.containsKey(trackId)) {
      throw StateError('Registration was not restored');
    }
    return known[trackId] ?? _a;
  }

  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) async => track.copyWith(title: '${track.title} enriched');
  @override
  Future<List<MusicTrack>> enrichTracks(
    List<MusicTrack> tracks, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) async {
    final result = <MusicTrack>[];
    for (var index = 0; index < tracks.length; index++) {
      result.add(await enrichTrack(tracks[index], isCancelled: isCancelled));
      onProgress?.call(index + 1, tracks.length);
    }
    return reverseEnrichment ? result.reversed.toList() : result;
  }

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    operations.add('resolve:$trackId');
    resolveExecutions++;
    if (resolveFailure != null) throw resolveFailure!;
    if (!forceRefresh && cache[trackId] != null) return cache[trackId]!;
    final effective = pickCode ?? known[trackId]?.pickCode;
    if (effective == null) throw StateError('Registration was not applied');
    return cache[trackId] = PlaybackSource(
      trackId: wrongSourceIdentity ? '115:wrong' : trackId,
      uri: Uri.https('media.test', '/$effective'),
    );
  }
}
