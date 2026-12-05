import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/mpv_replay_gain_backend.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

final class _Host {
  final properties = <String, String>{
    'replaygain': 'no',
    'replaygain-preamp': '0',
    'replaygain-fallback': '0',
    'replaygain-clip': 'no',
    'af': '@custom:anull',
    'volume': '47',
  };
  final writes = <(String, String)>[];
  final reads = <String>[];
  Future<bool> Function(String, String)? onWrite;
  Future<String?> Function(String)? onRead;
  int pauses = 0;
  bool failPause = false;
  late final backend = MpvReplayGainBackend(
    writeProperty: (name, value) async {
      writes.add((name, value));
      if (await onWrite?.call(name, value) ?? false) return;
      properties[name] = value;
    },
    readProperty: (name) async {
      reads.add(name);
      return await onRead?.call(name) ?? properties[name]!;
    },
    pause: () async {
      pauses++;
      if (failPause) throw StateError('pause failed');
    },
  );
  void verify({
    String mode = 'no',
    double preamp = 0,
    double fallback = 0,
    bool clip = false,
  }) {
    expect(properties['replaygain'], mode);
    expect(double.parse(properties['replaygain-preamp']!), preamp);
    expect(double.parse(properties['replaygain-fallback']!), fallback);
    expect(properties['replaygain-clip'], clip ? 'yes' : 'no');
    expect(properties['af'], '@custom:anull');
    expect(properties['volume'], '47');
  }
}

void main() {
  test(
    'native controls map track album and inverse clipping without af/volume',
    () async {
      final host = _Host();
      addTearDown(host.backend.close);
      await host.backend.apply(
        ReplayGainSettings(
          mode: ReplayGainMode.track,
          preampDb: 2,
          fallbackDb: -4,
        ),
      );
      host.verify(mode: 'track', preamp: 2, fallback: -4);
      await host.backend.apply(
        ReplayGainSettings(
          mode: ReplayGainMode.album,
          preampDb: -2,
          fallbackDb: -1,
          preventClipping: false,
        ),
      );
      host.verify(mode: 'album', preamp: -2, fallback: -1, clip: true);
      expect(
        host.writes.every((entry) => entry.$1.startsWith('replaygain')),
        isTrue,
      );
      for (final name in [
        'replaygain',
        'replaygain-preamp',
        'replaygain-fallback',
        'replaygain-clip',
      ]) {
        expect(host.reads.where((item) => item == name), hasLength(4));
      }
      expect(host.backend.stateUnknown, isFalse);
    },
  );

  test(
    'off resets fallback even with remembered nonneutral UI controls',
    () async {
      final host = _Host();
      addTearDown(host.backend.close);
      await host.backend.apply(
        ReplayGainSettings(
          mode: ReplayGainMode.album,
          preampDb: 4,
          fallbackDb: -6,
          preventClipping: false,
        ),
      );
      await host.backend.apply(
        ReplayGainSettings(
          preampDb: 12,
          fallbackDb: -12,
          preventClipping: false,
        ),
      );
      host.verify();
      expect(host.writes.last, ('replaygain', 'no'));
    },
  );

  for (final rejected in <(String, String)>[
    ('replaygain', 'album'),
    ('replaygain-preamp', '3.0'),
    ('replaygain-fallback', '-6.0'),
    ('replaygain-clip', 'yes'),
  ]) {
    test(
      'silent rejection of ${rejected.$1} restores every previous control',
      () async {
        final host = _Host();
        addTearDown(host.backend.close);
        await host.backend.apply(
          ReplayGainSettings(
            mode: ReplayGainMode.track,
            preampDb: -1,
            fallbackDb: -2,
          ),
        );
        var reject = true;
        host.onWrite = (name, value) async {
          if (reject && (name, value) == rejected) {
            reject = false;
            return true;
          }
          return false;
        };
        await expectLater(
          host.backend.apply(
            ReplayGainSettings(
              mode: ReplayGainMode.album,
              preampDb: 3,
              fallbackDb: -6,
              preventClipping: false,
            ),
          ),
          throwsStateError,
        );
        host.verify(mode: 'track', preamp: -1, fallback: -2);
        expect(host.backend.stateUnknown, isFalse);
        expect(host.pauses, 0);
      },
    );
  }

  test(
    'rollback verifies exact external values without application bounds',
    () async {
      final host = _Host();
      addTearDown(host.backend.close);
      host.properties.addAll({
        'replaygain': 'album',
        'replaygain-preamp': '20',
        'replaygain-fallback': '4',
        'replaygain-clip': 'yes',
      });
      var fail = true;
      host.onWrite = (name, value) async {
        if (fail && name == 'replaygain' && value == 'track') {
          fail = false;
          throw StateError('mutation error');
        }
        return false;
      };
      await expectLater(
        host.backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
        throwsStateError,
      );
      host.verify(mode: 'album', preamp: 20, fallback: 4, clip: true);
      expect(host.backend.stateUnknown, isFalse);
    },
  );

  test(
    'reused native exception during rollback is unknown and pauses',
    () async {
      final host = _Host();
      addTearDown(host.backend.close);
      final reused = StateError('same exception instance');
      host.onWrite = (_, _) async => throw reused;
      await expectLater(
        host.backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
        throwsA(isA<ReplayGainStateUnknownException>()),
      );
      expect(host.backend.stateUnknown, isTrue);
      expect(host.pauses, 1);
      host.onWrite = null;
      await host.backend.apply(ReplayGainSettings());
      host.verify();
      expect(host.backend.stateUnknown, isFalse);
    },
  );

  test(
    'initial unreadable state cannot mutate or claim a safe enabled state',
    () async {
      final host = _Host();
      addTearDown(host.backend.close);
      host.onRead = (_) async => 'not a valid native option';
      await expectLater(
        host.backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
        throwsA(isA<ReplayGainStateUnknownException>()),
      );
      expect(host.writes, isEmpty);
      expect(host.pauses, 1);
      expect(host.backend.stateUnknown, isTrue);
      var failSnapshot = true;
      host.onRead = (_) async {
        if (failSnapshot) {
          failSnapshot = false;
          throw StateError('snapshot unavailable');
        }
        return null;
      };
      await host.backend.apply(ReplayGainSettings(fallbackDb: -9));
      host.verify();
      expect(host.backend.stateUnknown, isFalse);
    },
  );

  test(
    'failed readback and failed rollback latch unknown even if pause fails',
    () async {
      final host = _Host()..failPause = true;
      addTearDown(host.backend.close);
      host.onRead = (name) async =>
          host.writes.isNotEmpty && name == 'replaygain-preamp' ? 'NaN' : null;
      await expectLater(
        host.backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
        throwsA(isA<ReplayGainStateUnknownException>()),
      );
      expect(host.backend.stateUnknown, isTrue);
      expect(host.pauses, 1);
      host.onRead = null;
      await host.backend.apply(ReplayGainSettings());
      expect(host.backend.stateUnknown, isFalse);
    },
  );

  test(
    'failed gain transaction rejects a resume already waiting at the gate',
    () async {
      final host = _Host();
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await host.backend.close();
      });
      host.onRead = (_) async {
        if (!entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        throw StateError('snapshot unavailable');
      };
      final applying = expectLater(
        host.backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
        throwsA(isA<ReplayGainStateUnknownException>()),
      );
      await entered.future;
      var played = false;
      final playing = expectLater(
        host.backend.runWhenConfirmed(() async => played = true),
        throwsA(isA<ReplayGainStateUnknownException>()),
      );
      release.complete();
      await Future.wait([applying, playing]);
      expect(played, isFalse);
      expect(host.pauses, 1);
      expect(host.writes, isEmpty);
      expect(host.backend.stateUnknown, isTrue);
    },
  );

  test(
    'a later failing gain transaction waits for the whole resume operation',
    () async {
      final host = _Host();
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await host.backend.close();
      });
      final events = <String>[];
      host.onRead = (_) async {
        events.add('gain-read');
        throw StateError('snapshot unavailable');
      };
      final playing = host.backend.runWhenConfirmed(() async {
        events.add('rate-prepare');
        entered.complete();
        await release.future;
        expect(host.pauses, 0);
        events.add('native-play');
      });
      await entered.future;
      final applying = expectLater(
        host.backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
        throwsA(isA<ReplayGainStateUnknownException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(events, ['rate-prepare']);
      expect(host.reads, isEmpty);
      expect(host.pauses, 0);
      release.complete();
      await Future.wait([playing, applying]);
      expect(events, ['rate-prepare', 'native-play', 'gain-read']);
      expect(host.pauses, 1);
      expect(host.backend.stateUnknown, isTrue);
    },
  );

  test(
    'failed gated action does not poison later gain or resume work',
    () async {
      final host = _Host();
      addTearDown(host.backend.close);
      final error = StateError('native play failed');
      final playing = expectLater(
        host.backend.runWhenConfirmed(() async => throw error),
        throwsA(same(error)),
      );
      final applying = host.backend.apply(
        ReplayGainSettings(mode: ReplayGainMode.album, preampDb: -3),
      );
      var retried = false;
      final retrying = host.backend.runWhenConfirmed(() async {
        host.verify(mode: 'album', preamp: -3);
        retried = true;
      });
      await Future.wait([playing, applying, retrying]);
      expect(retried, isTrue);
      expect(host.backend.stateUnknown, isFalse);
      expect(host.pauses, 0);
    },
  );

  test(
    'close drains gated resume and gain work and rejects new calls',
    () async {
      final host = _Host();
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await host.backend.close();
      });
      var played = false;
      final playing = host.backend.runWhenConfirmed(() async {
        entered.complete();
        await release.future;
        played = true;
      });
      await entered.future;
      final applying = host.backend.apply(
        ReplayGainSettings(mode: ReplayGainMode.album),
      );
      final drain = host.backend.close();
      expect(identical(host.backend.close(), drain), isTrue);
      var closed = false;
      final closing = drain.then((_) => closed = true);
      await expectLater(
        host.backend.runWhenConfirmed(() async {}),
        throwsStateError,
      );
      await expectLater(
        host.backend.apply(ReplayGainSettings()),
        throwsStateError,
      );
      expect(played, isFalse);
      expect(closed, isFalse);
      expect(host.reads, isEmpty);
      release.complete();
      await Future.wait([playing, applying, closing]);
      expect(played, isTrue);
      expect(closed, isTrue);
      host.verify(mode: 'album');
    },
  );

  test(
    'backend serializes snapshots and mutations and close drains accepted work',
    () async {
      final host = _Host();
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await host.backend.close();
      });
      var block = true;
      host.onWrite = (_, _) async {
        if (block) {
          block = false;
          entered.complete();
          await release.future;
        }
        return false;
      };
      final first = host.backend.apply(
        ReplayGainSettings(mode: ReplayGainMode.track),
      );
      await entered.future;
      final second = host.backend.apply(
        ReplayGainSettings(mode: ReplayGainMode.album),
      );
      var closed = false;
      final closing = host.backend.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(host.reads, hasLength(4));
      expect(closed, isFalse);
      await expectLater(
        host.backend.apply(ReplayGainSettings()),
        throwsStateError,
      );
      release.complete();
      await Future.wait([first, second, closing]);
      host.verify(mode: 'album');
      expect(closed, isTrue);
    },
  );
}
