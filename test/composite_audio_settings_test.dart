import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/composite_audio_settings.dart';
import 'package:tuneberth/features/playback/data/mpv_equalizer_backend.dart';
import 'package:tuneberth/features/playback/data/mpv_replay_gain_backend.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

final class _Deck {
  _Deck(this.name, this.events);

  final String name;
  final List<String> events;
  final id = Object();
  final filters = <String>['@unrelated:anull'];
  final properties = <String, String>{
    'replaygain': 'no',
    'replaygain-preamp': '0',
    'replaygain-fallback': '0',
    'replaygain-clip': 'no',
  };
  double preamp = 0;
  bool failSnapshot = false;
  bool failEqualizerOnce = false;
  bool poisonEqualizerOnce = false;
  bool rejectEqualizerWrites = false;
  bool failReplayGainOnce = false;
  bool rejectReplayGainWrites = false;
  bool failPause = false;
  Future<void> Function()? onSilent;
  Future<void> Function()? onPreamp;
  int pauses = 0;
  int silenceChecks = 0;
  int eqMutations = 0;
  int rgMutations = 0;

  late final equalizer = MpvEqualizerBackend(
    command: (args) async {
      events.add('$name:eq:${args[1]}');
      eqMutations++;
      if (rejectEqualizerWrites) return;
      final label = args[2].startsWith('@tuneberth-eq-format')
          ? 'tuneberth-eq-format'
          : 'tuneberth-eq';
      filters.removeWhere((filter) => filter.startsWith('@$label:'));
      if (args[1] == 'add') {
        var filter = args[2];
        if (label == 'tuneberth-eq') {
          final graph = filter.substring(
            '@tuneberth-eq:lavfi=['.length,
            filter.length - 1,
          );
          filter = '@tuneberth-eq:lavfi=graph=%${graph.length}%$graph';
        }
        filters.add(filter);
      }
      if (failEqualizerOnce && label == 'tuneberth-eq') {
        failEqualizerOnce = false;
        throw StateError('mutation failed after changing native graph');
      }
      if (poisonEqualizerOnce && label == 'tuneberth-eq') {
        poisonEqualizerOnce = false;
        rejectEqualizerWrites = true;
        throw StateError('native graph changed and subsequent writes failed');
      }
    },
    readFilters: () async {
      events.add('$name:eq:capture');
      if (failSnapshot) throw StateError('read unavailable');
      return filters.join(',');
    },
    applyPreampDb: (value) async {
      events.add('$name:preamp:$value');
      preamp = value;
      await onPreamp?.call();
    },
    readPreampDb: () async {
      events.add('$name:preamp:capture');
      return preamp;
    },
  );

  late final replayGain = MpvReplayGainBackend(
    writeProperty: (name, value) async {
      events.add('${this.name}:rg:write');
      rgMutations++;
      if (rejectReplayGainWrites) return;
      properties[name] = value;
      if (failReplayGainOnce) {
        failReplayGainOnce = false;
        throw StateError('mutation failed after changing native option');
      }
    },
    readProperty: (name) async {
      events.add('${this.name}:rg:capture');
      if (failSnapshot) throw StateError('read unavailable');
      return properties[name]!;
    },
    pause: pause,
  );

  late final participant = CompositeAudioSettingsParticipant(
    id: id,
    equalizer: equalizer,
    replayGain: replayGain,
    confirmSilent: () async {
      events.add('$name:silent');
      silenceChecks++;
      await onSilent?.call();
    },
    pause: pause,
  );

  Future<void> pause() async {
    events.add('$name:pause');
    pauses++;
    if (failPause) throw StateError('pause unavailable');
  }

  Future<void> close() async {
    await equalizer.close();
    await replayGain.close();
  }
}

EqualizerSettings _curve(double first, {double preamp = -2}) =>
    EqualizerSettings(
      enabled: true,
      preampDb: preamp,
      gains: [first, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    );

Future<void> _initialize(
  CompositeAudioSettings settings,
  List<_Deck> decks,
) async {
  for (final deck in decks) {
    await settings.register(deck.participant);
  }
  await settings.equalizerBackend.apply(EqualizerSettings());
  await settings.replayGainBackend.apply(ReplayGainSettings());
}

void main() {
  late List<String> events;
  late CompositeAudioSettings settings;
  late _Deck a;
  late _Deck b;

  setUp(() {
    events = [];
    settings = CompositeAudioSettings();
    a = _Deck('A', events);
    b = _Deck('B', events);
  });

  tearDown(() async {
    await settings.close();
    await a.close();
    await b.close();
  });

  test(
    'startup barrier needs both confirmed settings and silent admission',
    () async {
      await settings.register(a.participant);
      expect(events.first, 'A:silent');
      var starts = 0;
      await expectLater(
        settings.runWhenConfirmed(() async => starts++),
        throwsStateError,
      );
      await settings.equalizerBackend.apply(EqualizerSettings());
      await expectLater(
        settings.runWhenConfirmed(() async => starts++),
        throwsStateError,
      );
      await settings.replayGainBackend.apply(ReplayGainSettings());
      await settings.runWhenConfirmed(() async => starts++);
      expect(starts, 1);
      expect(a.silenceChecks, 1);
    },
  );

  test('captures both native decks before first EQ mutation', () async {
    await _initialize(settings, [a, b]);
    events.clear();
    await settings.equalizerBackend.apply(_curve(3));
    final firstWrite = events.indexWhere(
      (event) => event.startsWith('A:preamp:') && event != 'A:preamp:capture',
    );
    expect(firstWrite, greaterThan(events.indexOf('A:preamp:capture')));
    expect(firstWrite, greaterThan(events.indexOf('B:preamp:capture')));
    expect(a.preamp, -5);
    expect(b.preamp, -5);
    expect(a.filters, contains('@unrelated:anull'));
    expect(b.filters, contains('@unrelated:anull'));
  });

  test(
    'partial EQ failure restores each different actual native snapshot',
    () async {
      await a.equalizer.apply(_curve(1, preamp: -1));
      await b.equalizer.apply(_curve(-3, preamp: -4));
      await settings.register(a.participant);
      await settings.register(b.participant);
      final aBefore = List<String>.of(a.filters);
      final bBefore = List<String>.of(b.filters);
      final aPreamp = a.preamp;
      final bPreamp = b.preamp;
      b.failEqualizerOnce = true;
      await expectLater(
        settings.equalizerBackend.apply(_curve(6)),
        throwsStateError,
      );
      expect(a.filters, aBefore);
      expect(b.filters, bBefore);
      expect(a.preamp, aPreamp);
      expect(b.preamp, bPreamp);
      expect(settings.equalizerSettings, isNull);
      expect(settings.stateUnknown, isFalse);
    },
  );

  test(
    'partial ReplayGain failure restores all four actual options per deck',
    () async {
      a.properties.addAll({
        'replaygain': 'album',
        'replaygain-preamp': '3.0',
        'replaygain-fallback': '-7.0',
        'replaygain-clip': 'yes',
      });
      b.properties.addAll({
        'replaygain': 'track',
        'replaygain-preamp': '-2.0',
        'replaygain-fallback': '-5.0',
        'replaygain-clip': 'no',
      });
      await settings.register(a.participant);
      await settings.register(b.participant);
      final aBefore = Map<String, String>.of(a.properties);
      final bBefore = Map<String, String>.of(b.properties);
      b.failReplayGainOnce = true;
      await expectLater(
        settings.replayGainBackend.apply(
          ReplayGainSettings(mode: ReplayGainMode.album, preampDb: 8),
        ),
        throwsStateError,
      );
      expect(a.properties, aBefore);
      expect(b.properties, bBefore);
      expect(settings.replayGainSettings, isNull);
      expect(settings.stateUnknown, isFalse);
    },
  );

  test(
    'failed snapshot blocks all mutation and explicit off recovers',
    () async {
      await _initialize(settings, [a, b]);
      final aMutations = a.eqMutations;
      final bMutations = b.eqMutations;
      b.failSnapshot = true;
      await expectLater(
        settings.equalizerBackend.apply(_curve(4)),
        throwsA(isA<EqualizerStateUnknownException>()),
      );
      expect(a.eqMutations, aMutations);
      expect(b.eqMutations, bMutations);
      expect(settings.stateUnknown, isTrue);
      expect(a.pauses, greaterThan(0));
      expect(b.pauses, greaterThan(0));
      b.failSnapshot = false;
      await settings.equalizerBackend.apply(EqualizerSettings());
      expect(settings.stateUnknown, isFalse);
      await settings.runWhenConfirmed(() async {});
    },
  );

  test(
    'failed rollback latches health and pauses both despite one pause failure',
    () async {
      await _initialize(settings, [a, b]);
      await settings.equalizerBackend.apply(_curve(1));
      a.failPause = true;
      b.poisonEqualizerOnce = true;
      await expectLater(
        settings.equalizerBackend.apply(_curve(7)),
        throwsA(isA<EqualizerStateUnknownException>()),
      );
      expect(settings.stateUnknown, isTrue);
      expect(a.pauses, greaterThan(0));
      expect(b.pauses, greaterThan(0));
      var started = false;
      await expectLater(
        settings.runWhenConfirmed(() async {
          started = true;
        }),
        throwsStateError,
      );
      expect(started, isFalse);
      b.rejectEqualizerWrites = false;
      a.failPause = false;
      await settings.equalizerBackend.apply(EqualizerSettings());
      expect(settings.stateUnknown, isFalse);
    },
  );

  test(
    'late native processing health is forwarded and prevents resume',
    () async {
      await _initialize(settings, [a, b]);
      final failures = <CompositeAudioSettingsFailure>[];
      final subscription = settings.failures.listen(failures.add);
      addTearDown(subscription.cancel);
      a.equalizer.reportProcessingFailure();
      expect(settings.stateUnknown, isTrue);
      expect(failures.single.participantId, same(a.id));
      await expectLater(
        settings.runWhenConfirmed(() async {}),
        throwsStateError,
      );
      expect(a.pauses, greaterThan(0));
      expect(b.pauses, greaterThan(0));
      await settings.equalizerBackend.apply(EqualizerSettings());
      await settings.runWhenConfirmed(() async {});
    },
  );

  test('explicit ReplayGain off recovers unreadable native options without clearing other health', () async {
    await _initialize(settings, [a, b]);
    b.properties['replaygain'] = 'invalid';
    await expectLater(
      settings.replayGainBackend.apply(
        ReplayGainSettings(mode: ReplayGainMode.track),
      ),
      throwsA(isA<ReplayGainStateUnknownException>()),
    );
    expect(settings.stateUnknown, isTrue);
    await settings.equalizerBackend.apply(EqualizerSettings());
    expect(settings.stateUnknown, isTrue);
    await settings.replayGainBackend.apply(ReplayGainSettings());
    expect(settings.stateUnknown, isFalse);
    expect(b.properties['replaygain'], 'no');
    expect(double.parse(b.properties['replaygain-fallback']!), 0);
    await settings.runWhenConfirmed(() async {});
  });

  test(
    'health during delayed play pauses again after the play Future settles',
    () async {
      await _initialize(settings, [a, b]);
      final started = Completer<void>();
      final finish = Completer<void>();
      final play = settings.runWhenConfirmed(() async {
        started.complete();
        await finish.future;
        events.add('late-play-finished');
      });
      await started.future;
      b.equalizer.reportProcessingFailure();
      await Future<void>.delayed(Duration.zero);
      finish.complete();
      await expectLater(play, throwsStateError);
      expect(
        events.lastIndexOf('A:pause'),
        greaterThan(events.indexOf('late-play-finished')),
      );
      expect(
        events.lastIndexOf('B:pause'),
        greaterThan(events.indexOf('late-play-finished')),
      );
    },
  );

  test(
    'new standby is silent before synchronizing the current generation',
    () async {
      await _initialize(settings, [a]);
      final curve = _curve(2);
      final gain = ReplayGainSettings(mode: ReplayGainMode.album, preampDb: -2);
      await settings.equalizerBackend.apply(curve);
      await settings.replayGainBackend.apply(gain);
      final generation = settings.generation;
      events.clear();
      await settings.register(b.participant);
      expect(events.first, 'B:silent');
      expect(b.preamp, curve.effectivePreampDb);
      expect(b.properties['replaygain'], 'album');
      expect(settings.generation, generation);
      expect(settings.participantCount, 2);
      final c = _Deck('C', events);
      addTearDown(c.close);
      await expectLater(settings.register(c.participant), throwsStateError);
    },
  );

  test('failed standby admission restores native state and leaves caller ownership', () async {
    await _initialize(settings, [a]);
    await settings.equalizerBackend.apply(_curve(2));
    final bBefore = List<String>.of(b.filters);
    b.failEqualizerOnce = true;
    await expectLater(settings.register(b.participant), throwsStateError);
    expect(settings.participantCount, 1);
    expect(b.filters, bBefore);
    expect(b.preamp, 0);
    expect(b.pauses, 1);
  });

  test('unregistered disposed participant cannot send late health', () async {
    await _initialize(settings, [a, b]);
    await settings.unregister(b.id);
    b.equalizer.reportProcessingFailure();
    expect(settings.stateUnknown, isFalse);
    expect(settings.participantCount, 1);
    await settings.register(b.participant);
    expect(settings.participantCount, 2);
  });

  test(
    'EQ and ReplayGain share one transaction and close drains accepted work',
    () async {
      await _initialize(settings, [a, b]);
      final entered = Completer<void>();
      final finish = Completer<void>();
      a.onPreamp = () async {
        if (!entered.isCompleted) {
          entered.complete();
          await finish.future;
        }
      };
      final eq = settings.equalizerBackend.apply(_curve(2));
      await entered.future;
      final rgMutations = a.rgMutations;
      final rg = settings.replayGainBackend.apply(
        ReplayGainSettings(mode: ReplayGainMode.track),
      );
      var closed = false;
      final close = settings.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(a.rgMutations, rgMutations);
      expect(closed, isFalse);
      await expectLater(
        settings.equalizerBackend.apply(EqualizerSettings()),
        throwsStateError,
      );
      finish.complete();
      await eq;
      await rg;
      await close;
      expect(closed, isTrue);
      expect(a.properties['replaygain'], 'track');
      expect(b.properties['replaygain'], 'track');
    },
  );

  test(
    'snapshot restores adapter-only EQ state without touching foreign filters',
    () async {
      a.filters.add('@tuneberth-eq-format:format=format=floatp');
      final snapshot = await a.equalizer.captureNativeState();
      await a.equalizer.apply(_curve(4));
      await a.equalizer.restoreNativeState(snapshot);
      expect(a.filters, [
        '@unrelated:anull',
        '@tuneberth-eq-format:format=format=floatp',
      ]);
      expect(a.preamp, 0);
    },
  );
}
