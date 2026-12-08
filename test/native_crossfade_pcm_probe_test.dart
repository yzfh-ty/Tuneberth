import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/crossfade_playback_engine.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/native_playback_audio.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

const _environmentKey = 'TUNEBERTH_NATIVE_CROSSFADE_PROBE_DIR';
const _fade = Duration(seconds: 3);

/// A zone-local genuine HttpClient; Flutter's global test client stays intact.
final class _RealHttpOverrides extends HttpOverrides {}

final class _Timeline {
  _Timeline(this.directory);
  final Directory directory;
  final events = <Map<String, Object?>>[];

  void mark(
    String scenario,
    String event, [
    Map<String, Object?> data = const {},
  ]) {
    final pcm = File('${directory.path}/capture.s16le');
    events.add({
      'scenario': scenario,
      'event': event,
      'captureSample': pcm.existsSync() ? pcm.lengthSync() ~/ 2 : 0,
      'utcMicros': DateTime.now().microsecondsSinceEpoch,
      ...data,
    });
  }

  Future<void> save(
    Map<String, Object?> result,
  ) => File('${directory.path}/native-result.json').writeAsString(
    '${const JsonEncoder.withIndent('  ').convert({...result, 'events': events})}\n',
    flush: true,
  );
}

final class _ProbeGateway implements Cloud115Gateway {
  _ProbeGateway(this.directory);
  final Directory directory;
  late HttpServer server;
  late StreamSubscription<HttpRequest> subscription;
  final pending = <Future<void>>{};
  final requests = <String, int>{};
  int epoch = 0;
  int refreshes = 0;
  int forbidden = 0;
  bool started = false;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    started = true;
    subscription = server.listen((request) {
      late Future<void> operation;
      operation = _handle(request)
          .whenComplete(() => pending.remove(operation));
      pending.add(operation);
      operation.ignore();
    });
  }

  Uri get sharedUri => Uri.http('127.0.0.1:${server.port}', '/shared.wav');
  PlaybackSource source(String id, String credential) => PlaybackSource(
    trackId: id,
    uri: sharedUri,
    headers: {'X-Tuneberth-Probe-Audio': credential},
    expiresAt: DateTime.now().add(const Duration(minutes: 5)),
  );

  Future<void> _handle(HttpRequest request) async {
    final credential = request.headers.value('X-Tuneberth-Probe-Audio') ?? '';
    requests.update(credential, (value) => value + 1, ifAbsent: () => 1);
    try {
      if (credential == 'stale-b') {
        forbidden++;
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      if (credential != 'a' && credential != 'fresh-b') {
        request.response.statusCode = HttpStatus.unauthorized;
        await request.response.close();
        return;
      }
      final bytes = await File(
        '${directory.path}/${credential == 'a' ? 'a' : 'b'}.wav',
      ).readAsBytes();
      var first = 0;
      var last = bytes.length - 1;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
        if (match == null) throw StateError('Unexpected native HTTP range');
        first = int.parse(match[1]!);
        if (match[2]!.isNotEmpty) last = int.parse(match[2]!);
        if (first >= bytes.length) {
          request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */${bytes.length}',
          );
          await request.response.close();
          return;
        }
        last = last.clamp(first, bytes.length - 1);
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $first-$last/${bytes.length}',
        );
      }
      request.response.headers
        ..contentType = ContentType('audio', 'wav')
        ..set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.contentLength = last - first + 1;
      if (request.method != 'HEAD') {
        for (var offset = first; offset <= last; offset += 16384) {
          request.response.add(
            bytes.sublist(offset, (offset + 16384).clamp(offset, last + 1)),
          );
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }
      await request.response.close();
    } on IOException {
      // Revoking a production transport legitimately closes its upstream.
    }
  }

  @override
  int get sessionEpoch => epoch;
  @override
  void registerKnownTrack(MusicTrack track) {}
  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    if (forceRefresh) refreshes++;
    return source(trackId, trackId.endsWith(':a') ? 'a' : 'fresh-b');
  }

  Future<void> close() async {
    if (!started) return;
    await server.close(force: true);
    await subscription.cancel();
    await Future.wait(
      pending.toList().map((operation) => operation.catchError((Object _) {})),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected probe gateway operation');
}

typedef _OpenNative = ffi.Int32 Function(ffi.Pointer<Utf8>, ffi.Int32);
typedef _OpenDart = int Function(ffi.Pointer<Utf8>, int);
typedef _CloseNative = ffi.Int32 Function(ffi.Int32);
typedef _CloseDart = int Function(int);
typedef _SeekNative = ffi.Int64 Function(ffi.Int32, ffi.Int64, ffi.Int32);
typedef _SeekDart = int Function(int, int, int);

final class _FdLease {
  _FdLease(this.id, this.descriptor, this.role);
  final String id;
  final int descriptor;
  final String role;
  Object? occurrence;
  bool closed = false;
  bool retiredBeforeClose = false;
}

final class _FdProvider {
  _FdProvider(this.directory, this.timeline, this.scenario) {
    final libc = ffi.DynamicLibrary.open('libc.so.6');
    open = libc.lookupFunction<_OpenNative, _OpenDart>('open');
    closeDescriptor = libc.lookupFunction<_CloseNative, _CloseDart>('close');
    seek = libc.lookupFunction<_SeekNative, _SeekDart>('lseek');
  }
  final Directory directory;
  final _Timeline timeline;
  final String scenario;
  late final _OpenDart open;
  late final _CloseDart closeDescriptor;
  late final _SeekDart seek;
  final leases = <String, _FdLease>{};
  final retired = Set<Object>.identity();
  int serial = 0;
  bool owningNativeDisposalConfirmed = false;
  final channel = const MethodChannel('test/tuneberth/native-crossfade-saf');

  Uri uri(String role) =>
      Uri.parse('content://tuneberth.probe/tree/probe/document/$role');

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'openPlayback') {
      final args = call.arguments as Map;
      final role = Uri.parse(args['documentUri'] as String).pathSegments.last;
      if (role != 'a' && role != 'b') {
        throw StateError('Unknown probe document');
      }
      final path = '${directory.path}/$role.wav'.toNativeUtf8();
      final int fd;
      try {
        fd = open(path, 0x80000); // O_RDONLY | O_CLOEXEC on Linux.
      } finally {
        calloc.free(path);
      }
      if (fd < 0) {
        throw StateError('The real probe descriptor could not be opened');
      }
      final id = 'probe-${++serial}';
      leases[id] = _FdLease(id, fd, role);
      timeline.mark(scenario, 'fd-open', {
        'lease': id,
        'role': role,
        'descriptor': fd,
      });
      return {
        'leaseId': id,
        'uri': 'fd://$fd',
        'seekable': seek(fd, 0, 1) >= 0,
      };
    }
    if (call.method == 'releasePlayback') {
      final id = (call.arguments as Map)['leaseId'] as String;
      final lease = leases[id];
      if (lease == null || lease.closed) {
        throw StateError('An FD lease was released twice');
      }
      lease.retiredBeforeClose =
          lease.occurrence == null || retired.contains(lease.occurrence);
      if (!lease.retiredBeforeClose && !owningNativeDisposalConfirmed) {
        throw StateError(
          'A borrowed FD was closed before native reader retirement',
        );
      }
      if (closeDescriptor(lease.descriptor) != 0) {
        throw StateError('A real FD close was not acknowledged');
      }
      lease.closed = true;
      timeline.mark(scenario, 'fd-close', {
        'lease': id,
        'role': lease.role,
        'retiredBeforeClose': lease.retiredBeforeClose,
        'owningNativeDisposalConfirmed': owningNativeDisposalConfirmed,
      });
      return null;
    }
    throw MissingPluginException(call.method);
  }

  void bind(String role, Object token) {
    final pending = leases.values
        .where(
          (lease) =>
              lease.role == role && lease.occurrence == null && !lease.closed,
        )
        .toList();
    if (pending.length != 1) {
      throw StateError('A unique FD lease was not opened for the occurrence');
    }
    pending.single.occurrence = token;
  }

  bool live(String role) =>
      leases.values.any((lease) => lease.role == role && !lease.closed);
  void onRetired(PlaybackOccurrence occurrence) {
    retired.add(occurrence.token);
    timeline.mark(scenario, 'native-reader-retired', {
      'trackId': occurrence.trackId,
    });
  }
}

final class _NativeProbe {
  _NativeProbe(
    this.audio,
    this.crossfade,
    this.engine,
    this.timeline,
    this.scenario,
    this.provider,
    this.safLibrary,
  ) {
    stateSubscription = engine.states.listen((state) {
      latest = state;
      if (state.status == PlaybackStatus.error) {
        timeline.mark(scenario, 'playback-error', {
          'message': state.errorMessage ?? '',
        });
      }
    });
    transitionSubscription = crossfade.transitions.listen((event) {
      transitions.add(event);
      timeline.mark(scenario, 'identity-commit', {
        'incoming': event.toOccurrence.trackId,
      });
    });
    outgoingSubscription = crossfade.outgoingPlaybackEnded.listen((event) {
      outgoing.add(event);
      timeline.mark(scenario, 'outgoing-ended', {
        'positionMicros': event.finalPosition.inMicroseconds,
      });
    });
    retirementSubscription = crossfade.retiredOccurrences.listen(
      (event) => provider?.onRetired(event),
    );
  }
  final NativePlaybackAudio audio;
  final CrossfadePlaybackEngine crossfade;
  final PlaybackEngine engine;
  final _Timeline timeline;
  final String scenario;
  final _FdProvider? provider;
  final AndroidSafLibrary? safLibrary;
  PlaybackState latest = const PlaybackState(status: PlaybackStatus.idle);
  final transitions = <PlaybackTransition>[];
  final outgoing = <OutgoingPlaybackEnded>[];
  late final StreamSubscription<PlaybackState> stateSubscription;
  late final StreamSubscription<PlaybackTransition> transitionSubscription;
  late final StreamSubscription<OutgoingPlaybackEnded> outgoingSubscription;
  late final StreamSubscription<PlaybackOccurrence> retirementSubscription;

  static Future<_NativeProbe> create(
    _ProbeGateway gateway,
    _Timeline timeline,
    String scenario, {
    bool descriptors = false,
  }) async {
    final audio = NativePlaybackAudio(
      gateway: gateway,
      enableCompositeSettings: true,
    );
    CrossfadePlaybackEngine? crossfade;
    AndroidSafLibrary? library;
    try {
      final primary = audio.createDeck();
      await audio.configureDeck(primary);
      await audio.settings!.equalizerBackend.apply(EqualizerSettings());
      await audio.settings!.replayGainBackend.apply(ReplayGainSettings());
      crossfade = CrossfadePlaybackEngine(
        primary: primary,
        createStandby: audio.createDeck,
        configureDeck: audio.configureDeck,
        onDeckDisposed: audio.onDeckDisposed,
        runWhenSettingsConfirmed: audio.settings!.runWhenConfirmed,
        settings: const CrossfadeSettings(enabled: true, duration: _fade),
        outputCapability: const CrossfadeCapability(
          available: true,
          supportsHttpSources: true,
          supportsFileDescriptors: true,
        ),
        startTimeout: const Duration(seconds: 6),
      );
      final devices = await primary.listAudioDevices();
      final sink = Platform.environment['PULSE_SINK'];
      final device = devices
          .where((device) => device.id == 'pulse/$sink')
          .firstOrNull;
      if (device == null) {
        throw StateError(
          'The private common PulseAudio sink was not offered by libmpv',
        );
      }
      await crossfade.setAudioDevice(device.id);
      await crossfade.setVolume(0.8);
      _FdProvider? provider;
      PlaybackEngine engine = crossfade;
      if (descriptors) {
        provider = _FdProvider(timeline.directory, timeline, scenario);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(provider.channel, provider.handle);
        library = AndroidSafLibrary(channel: provider.channel);
        engine = SafPlaybackEngine(engine: crossfade, library: library);
      }
      return _NativeProbe(
        audio,
        crossfade,
        engine,
        timeline,
        scenario,
        provider,
        library,
      );
    } catch (_) {
      await crossfade?.dispose();
      await library?.dispose();
      await audio.closeAfterInitializationFailure();
      rethrow;
    }
  }

  Future<void> waitFor(
    bool Function() condition,
    String reason, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (latest.status == PlaybackStatus.error) {
        throw StateError('Native playback failed while $reason');
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Native deadline exceeded while $reason');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  SuccessorPlan plan(PlaybackSource source) => SuccessorPlan(
    planToken: Object(),
    fromOccurrence: crossfade.currentOccurrence!,
    toOccurrence: PlaybackOccurrence(trackId: source.trackId),
    source: source,
    strategy: SuccessorTransitionStrategy.crossfade,
    crossfadeDuration: _fade,
  );

  Future<void> close() async {
    Object? failure;
    StackTrace? failureStack;
    Future<void> attempt(Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }

    var nativeDisposed = false;
    await attempt(() async {
      await engine.dispose();
      nativeDisposed = true;
    });
    if (!nativeDisposed) {
      // A failed wrapper disposal keeps its real deck owners. Retry only the
      // exact production factory owners before releasing any borrowed FD.
      await attempt(() async {
        await audio.closeAfterInitializationFailure();
        nativeDisposed = true;
      });
    }
    if (nativeDisposed) {
      provider?.owningNativeDisposalConfirmed = true;
      await attempt(() async => safLibrary?.dispose());
      await attempt(audio.settings!.close);
    }
    if (audio.settings!.participantCount != 0 ||
        provider?.leases.values.any((lease) => !lease.closed) == true) {
      failure ??= StateError('Native audio resources survived the probe drain');
      failureStack ??= StackTrace.current;
    }
    await attempt(stateSubscription.cancel);
    await attempt(transitionSubscription.cancel);
    await attempt(outgoingSubscription.cancel);
    await attempt(retirementSubscription.cancel);
    if (provider != null && nativeDisposed) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(provider!.channel, null);
    }
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  }
}

Future<void> _overlap(
  _ProbeGateway gateway,
  _Timeline timeline,
  String scenario, {
  bool http = false,
  bool descriptors = false,
}) async {
  final probe = await _NativeProbe.create(
    gateway,
    timeline,
    scenario,
    descriptors: descriptors,
  );
  final idA = '$scenario:a';
  final idB = '$scenario:b';
  PlaybackSource source(String id, String role) => http
      ? gateway.source(id, role == 'a' ? 'a' : 'stale-b')
      : PlaybackSource(
          trackId: id,
          uri: descriptors
              ? probe.provider!.uri(role)
              : Uri.file('${timeline.directory.path}/$role.wav'),
        );
  timeline.mark(scenario, 'case-start');
  try {
    await probe.engine.load(
      source(idA, 'a'),
      position: const Duration(seconds: 2),
    );
    probe.provider?.bind('a', probe.crossfade.currentOccurrence!.token);
    await probe.engine.play();
    await probe.waitFor(
      () => probe.latest.status == PlaybackStatus.playing,
      'confirming primary playback',
    );
    timeline.mark(scenario, 'single-start');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    timeline.mark(scenario, 'single-end');
    final plan = probe.plan(source(idB, 'b'));
    await (probe.engine as SuccessorPlaybackControl).prepareNext(plan);
    probe.provider?.bind('b', plan.toOccurrence.token);
    timeline.mark(scenario, 'candidate-prepared');
    await probe.waitFor(
      () => probe.transitions.any(
        (event) => identical(event.toOccurrence.token, plan.toOccurrence.token),
      ),
      'waiting for real overlap identity',
    );
    timeline.mark(scenario, 'fade-start');
    await Future<void>.delayed(const Duration(milliseconds: 900));
    timeline.mark(scenario, 'pause-request');
    await probe.engine.pause();
    timeline.mark(scenario, 'paused');
    if (descriptors &&
        (!probe.provider!.live('a') || !probe.provider!.live('b'))) {
      throw StateError('Pausing released a still-borrowed FD');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    timeline.mark(scenario, 'resume-request');
    await probe.engine.play();
    timeline.mark(scenario, 'resumed');
    await probe.waitFor(
      () => probe.outgoing.any(
        (event) => identical(event.occurrence.token, plan.fromOccurrence.token),
      ),
      'waiting for the outgoing real owner',
    );
    timeline.mark(scenario, 'tail-ended');
    if (descriptors) {
      await probe.waitFor(
        () => !probe.provider!.live('a'),
        'waiting for outgoing descriptor retirement',
      );
      if (!probe.provider!.live('b')) {
        throw StateError('Incoming descriptor retired while it still plays');
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 650));
    timeline.mark(scenario, 'b-only-end');
    await probe.engine.stop();
    timeline.mark(scenario, 'stopped');
    await Future<void>.delayed(const Duration(milliseconds: 400));
  } finally {
    await probe.close();
    timeline.mark(scenario, 'case-end');
  }
}

Future<void> _cancelFd(_ProbeGateway gateway, _Timeline timeline) async {
  const scenario = 'fd-cancel';
  final probe = await _NativeProbe.create(
    gateway,
    timeline,
    scenario,
    descriptors: true,
  );
  timeline.mark(scenario, 'case-start');
  try {
    await probe.engine.load(
      PlaybackSource(trackId: '$scenario:a', uri: probe.provider!.uri('a')),
    );
    probe.provider!.bind('a', probe.crossfade.currentOccurrence!.token);
    await probe.engine.play();
    await probe.waitFor(
      () => probe.latest.status == PlaybackStatus.playing,
      'confirming cancellation primary',
    );
    timeline.mark(scenario, 'single-start');
    await Future<void>.delayed(const Duration(milliseconds: 650));
    timeline.mark(scenario, 'single-end');
    final plan = probe.plan(
      PlaybackSource(trackId: '$scenario:b', uri: probe.provider!.uri('b')),
    );
    await (probe.engine as SuccessorPlaybackControl).prepareNext(plan);
    probe.provider!.bind('b', plan.toOccurrence.token);
    timeline.mark(scenario, 'cancel-request');
    await (probe.engine as SuccessorPlaybackControl).cancelPreparedNext(
      plan.planToken,
    );
    await probe.waitFor(
      () => !probe.provider!.live('b'),
      'draining the cancelled descriptor',
    );
    if (probe.transitions.isNotEmpty) {
      throw StateError('A cancelled candidate committed an identity');
    }
    timeline.mark(scenario, 'cancelled');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    timeline.mark(scenario, 'cancel-observed');
  } finally {
    await probe.close();
    timeline.mark(scenario, 'case-end');
  }
}

Future<void> _revokeHttp(_ProbeGateway gateway, _Timeline timeline) async {
  const scenario = 'http-revoke';
  final probe = await _NativeProbe.create(gateway, timeline, scenario);
  timeline.mark(scenario, 'case-start');
  try {
    await probe.engine.load(
      gateway.source('$scenario:a', 'a'),
      position: const Duration(seconds: 2),
    );
    await probe.engine.play();
    await probe.waitFor(
      () => probe.latest.status == PlaybackStatus.playing,
      'confirming revocation primary',
    );
    timeline.mark(scenario, 'single-start');
    await Future<void>.delayed(const Duration(milliseconds: 650));
    timeline.mark(scenario, 'single-end');
    final plan = probe.plan(gateway.source('$scenario:b', 'stale-b'));
    await probe.crossfade.prepareNext(plan);
    await probe.waitFor(
      () => probe.transitions.isNotEmpty,
      'starting account-scoped overlap',
    );
    timeline.mark(scenario, 'fade-start');
    await Future<void>.delayed(const Duration(milliseconds: 950));
    timeline.mark(scenario, 'revoke-request');
    gateway.epoch++;
    await probe.audio.invalidateHttpSources();
    timeline.mark(scenario, 'revoked');
    await Future<void>.delayed(const Duration(milliseconds: 900));
    timeline.mark(scenario, 'revoke-observed');
    if (probe.latest.status == PlaybackStatus.playing) {
      throw StateError('Account revocation left public playback running');
    }
  } finally {
    await probe.close();
    timeline.mark(scenario, 'case-end');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final path = Platform.environment[_environmentKey];
  final enabled = path != null && path.isNotEmpty && Platform.isLinux;
  test(
    'native crossfade common-output PCM and borrowed descriptor probe',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final directory = Directory(path!);
      final timeline = _Timeline(directory);
      final gateway = _ProbeGateway(directory);
      var passed = false;
      Object? failure;
      try {
        MediaKitPlaybackEngine.ensureInitialized();
        await gateway.start();
        await _overlap(gateway, timeline, 'local');
        await _overlap(gateway, timeline, 'http', http: true);
        await _overlap(gateway, timeline, 'fd', descriptors: true);
        await _cancelFd(gateway, timeline);
        await _revokeHttp(gateway, timeline);
        if (gateway.refreshes < 2 ||
            gateway.forbidden < 2 ||
            (gateway.requests['a'] ?? 0) == 0 ||
            (gateway.requests['fresh-b'] ?? 0) == 0) {
          throw StateError(
            'Independent real HTTP credentials and 403 refresh were not exercised',
          );
        }
        passed = true;
      } catch (error) {
        failure = error;
        rethrow;
      } finally {
        try {
          await gateway.close();
        } catch (error) {
          passed = false;
          failure ??= error;
          rethrow;
        } finally {
          await timeline.save({
            'status': passed ? 'passed' : 'failed',
            if (failure != null) 'errorType': failure.runtimeType.toString(),
            'productionFactory': 'NativePlaybackAudio',
            'realPlayers': true,
            'http': {
              'refreshes': gateway.refreshes,
              'forbiddenResponses': gateway.forbidden,
              'requestCounts': gateway.requests,
            },
            'hardwareOutputVerified': false,
            'real115Verified': false,
            'realAndroidProviderVerified': false,
          });
        }
      }
    }, _RealHttpOverrides()),
    skip: enabled ? false : 'Opt in via tool/crossfade_pcm_smoke.py; requires a private PulseAudio monitor.',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
