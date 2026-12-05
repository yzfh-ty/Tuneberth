import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/mpv_equalizer_backend.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';

/// Emulates mpv's length-quoted option printer, including unrelated filters.
final class _FilterHost {
  _FilterHost() {
    addTearDown(() => backend.close());
  }

  final filters = <String>['@replaygain:volume=volume=0.8'];
  final commands = <List<String>>[];
  bool rejectNext = false;
  bool throwAfterNextMutation = false;
  bool corruptNextReadback = false;
  bool throwNextRead = false;
  bool failReadAfterNextGraphMutation = false;
  bool corruptReadAfterNextGraphMutation = false;
  bool rejectRollbackAfterReadFailure = false;
  final preampRequests = <double>[];
  final events = <String>[];
  double preampDb = 0;
  int? failPreampRequest;

  late final backend = MpvEqualizerBackend(
    command: command,
    readFilters: readFilters,
    applyPreampDb: applyPreamp,
  );

  Future<void> applyPreamp(double value) async {
    events.add('preamp:$value');
    preampRequests.add(value);
    preampDb = value;
    if (preampRequests.length == failPreampRequest) {
      throw StateError('native volume mutation failed');
    }
  }

  Future<void> command(List<String> command) async {
    final isFormat = command[2].contains('tuneberth-eq-format');
    events.add('${command[1]}${isFormat ? '-format' : ''}');
    commands.add(List.of(command));
    if (rejectNext) {
      rejectNext = false;
      return;
    }
    if (command[1] == 'add') {
      expect(command[0], 'af');
      if (isFormat) {
        expect(command[2], '@tuneberth-eq-format:format=format=floatp');
        filters.removeWhere(
          (value) => value.startsWith('@tuneberth-eq-format:'),
        );
        filters.add(command[2]);
      } else {
        expect(command[2], startsWith('@tuneberth-eq:lavfi=['));
        expect(command[2], endsWith(']'));
        final graph = command[2].substring(
          '@tuneberth-eq:lavfi=['.length,
          command[2].length - 1,
        );
        filters.removeWhere((value) => value.startsWith('@tuneberth-eq:'));
        filters.add('@tuneberth-eq:lavfi=graph=%${graph.length}%$graph');
        if (failReadAfterNextGraphMutation) {
          failReadAfterNextGraphMutation = false;
          throwNextRead = true;
        }
        if (corruptReadAfterNextGraphMutation) {
          corruptReadAfterNextGraphMutation = false;
          corruptNextReadback = true;
        }
      }
    } else {
      final label = isFormat ? 'tuneberth-eq-format' : 'tuneberth-eq';
      expect(command, ['af', 'remove', '@$label']);
      filters.removeWhere((value) => value.startsWith('@$label:'));
    }
    if (throwAfterNextMutation) {
      throwAfterNextMutation = false;
      throw StateError('native mutation failed');
    }
  }

  Future<String> readFilters() async {
    if (throwNextRead) {
      throwNextRead = false;
      if (rejectRollbackAfterReadFailure) rejectNext = true;
      throw StateError('native read failed');
    }
    if (corruptNextReadback) {
      corruptNextReadback = false;
      return '@tuneberth-eq:lavfi=graph=%999%truncated';
    }
    return filters.join(',');
  }
}

void main() {
  test('graph includes each configured frequency and conservative preamp', () {
    final settings = EqualizerSettings(
      enabled: true,
      preampDb: -3,
      gains: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
    );
    final graph = MpvEqualizerBackend.buildFilterGraph(settings);
    expect(settings.effectivePreampDb, -58);
    expect(graph, isNot(contains('volume=')));
    for (var i = 0; i < EqualizerSettings.frequenciesHz.length; i++) {
      expect(
        graph,
        contains(
          'equalizer=f=${EqualizerSettings.frequenciesHz[i]}:t=o:w=1:'
          'g=${(i + 1).toStringAsFixed(3)}',
        ),
      );
    }
    expect(RegExp('equalizer=f=').allMatches(graph!), hasLength(10));
  });

  test('zero-gain bands are bypassed and cuts do not consume headroom', () {
    final settings = EqualizerSettings(
      enabled: true,
      preampDb: -2,
    ).withBand(0, 4).withBand(5, -3.5);
    expect(
      MpvEqualizerBackend.buildFilterGraph(settings),
      'equalizer=f=31:t=o:w=1:g=4.000:r=f32,'
      'equalizer=f=1000:t=o:w=1:g=-3.500:r=f32',
    );
    expect(
      MpvEqualizerBackend.buildFilterGraph(EqualizerSettings(enabled: true)),
      isNull,
    );
  });

  test(
    'label replacement reads back graph and preserves unrelated filters',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      final updated = initial.withBand(9, -4);
      await host.backend.apply(initial);
      host.filters.add('@compressor:acompressor=threshold=0.5');
      await host.backend.apply(updated);
      expect(host.commands.map((command) => command[1]), ['add', 'add', 'add']);
      expect(host.filters, hasLength(4));
      expect(host.filters.first, '@replaygain:volume=volume=0.8');
      expect(host.filters[1], '@tuneberth-eq-format:format=format=floatp');
      expect(host.filters[2], '@compressor:acompressor=threshold=0.5');
      expect(
        host.filters.last,
        endsWith(MpvEqualizerBackend.buildFilterGraph(updated)!),
      );
    },
  );

  test(
    'disable removes only owned filter and repeated disable is harmless',
    () async {
      final host = _FilterHost();
      host.filters.add('@tuneberth-eq-other:lavfi=graph=anull');
      await host.backend.apply(EqualizerSettings(enabled: true).withBand(1, 2));
      await host.backend.apply(EqualizerSettings());
      final commandsAfterRemoval = host.commands.length;
      await host.backend.apply(EqualizerSettings());
      expect(host.commands, hasLength(commandsAfterRemoval));
      expect(host.commands.last, ['af', 'remove', '@tuneberth-eq-format']);
      expect(host.filters, [
        '@replaygain:volume=volume=0.8',
        '@tuneberth-eq-other:lavfi=graph=anull',
      ]);
    },
  );

  test(
    'silent rejected replacement is detected and old graph restored',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      final verifiedFilters = List.of(host.filters);
      host.rejectNext = true;
      await expectLater(
        host.backend.apply(initial.withBand(1, 5)),
        throwsStateError,
      );
      expect(host.filters, verifiedFilters);
      expect(host.commands, hasLength(4));
      await host.backend.apply(initial.withBand(1, -3));
      expect(host.filters, isNot(verifiedFilters));
    },
  );

  test('silent rejected first filter leaves no equalizer installed', () async {
    final host = _FilterHost()..rejectNext = true;
    await expectLater(
      host.backend.apply(EqualizerSettings(enabled: true).withBand(0, 2)),
      throwsStateError,
    );
    expect(host.filters, ['@replaygain:volume=volume=0.8']);
  });

  test('rejected graph also removes its provisional format adapter', () async {
    final host = _FilterHost();
    host.filters.add('@tuneberth-eq-format:format=format=floatp');
    host.rejectNext = true;
    await expectLater(
      host.backend.apply(EqualizerSettings(enabled: true).withBand(5, -6)),
      throwsStateError,
    );
    expect(host.filters, ['@replaygain:volume=volume=0.8']);
    expect(host.commands, [
      [
        'af',
        'add',
        '@tuneberth-eq:lavfi=[equalizer=f=1000:t=o:w=1:g=-6.000:r=f32]',
      ],
      ['af', 'remove', '@tuneberth-eq-format'],
    ]);
  });

  test('missing adapter is rebuilt before the surviving graph', () async {
    final host = _FilterHost();
    final initial = EqualizerSettings(enabled: true).withBand(5, -6);
    await host.backend.apply(initial);
    host.filters.removeWhere(
      (filter) => filter.startsWith('@tuneberth-eq-format:'),
    );
    host.commands.clear();
    host.filters.add('@compressor:acompressor=threshold=0.5');
    await host.backend.apply(initial.withBand(4, -2));
    expect(host.commands.map((command) => command.take(2).join(' ')), [
      'af remove',
      'af add',
      'af add',
    ]);
    expect(host.commands.first.last, '@tuneberth-eq');
    expect(host.filters.take(3), [
      '@replaygain:volume=volume=0.8',
      '@compressor:acompressor=threshold=0.5',
      '@tuneberth-eq-format:format=format=floatp',
    ]);
    expect(host.filters.last, contains('equalizer=f=500:'));
  });

  test('wrong adapter is replaced instead of trusting its label', () async {
    final host = _FilterHost();
    host.filters.add('@tuneberth-eq-format:format=format=s16');
    await host.backend.apply(EqualizerSettings(enabled: true).withBand(5, -6));
    expect(host.commands.first, ['af', 'remove', '@tuneberth-eq-format']);
    expect(host.filters, hasLength(3));
    expect(host.filters[1], '@tuneberth-eq-format:format=format=floatp');
    expect(host.filters.last, contains('equalizer=f=1000:'));
  });

  test(
    'silent failed removal restores prior verified curve and can retry',
    () async {
      final host = _FilterHost();
      await host.backend.apply(EqualizerSettings(enabled: true).withBand(0, 2));
      final verifiedFilters = List.of(host.filters);
      host.rejectNext = true;
      await expectLater(
        host.backend.apply(EqualizerSettings()),
        throwsStateError,
      );
      expect(host.filters, verifiedFilters);
      await host.backend.apply(EqualizerSettings());
      expect(host.filters, ['@replaygain:volume=volume=0.8']);
    },
  );

  test(
    'mutation exception restores curve even when native changed before throw',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      final verifiedFilters = List.of(host.filters);
      host.throwAfterNextMutation = true;
      await expectLater(
        host.backend.apply(initial.withBand(1, 4)),
        throwsStateError,
      );
      expect(host.filters, verifiedFilters);
    },
  );

  test(
    'failed first mutation rolls back its provisional native filter',
    () async {
      final host = _FilterHost()..throwAfterNextMutation = true;
      await expectLater(
        host.backend.apply(EqualizerSettings(enabled: true).withBand(0, 1)),
        throwsStateError,
      );
      expect(host.filters, ['@replaygain:volume=volume=0.8']);
      expect(host.commands.last, ['af', 'remove', '@tuneberth-eq-format']);
    },
  );

  test(
    'truncated length quoting fails verification instead of false success',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      final verifiedFilters = List.of(host.filters);
      host.corruptReadAfterNextGraphMutation = true;
      await expectLater(
        host.backend.apply(initial.withBand(1, 4)),
        throwsStateError,
      );
      expect(host.filters, verifiedFilters);
    },
  );

  test(
    'read exception after application restores prior verified graph',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      final verifiedFilters = List.of(host.filters);
      host.failReadAfterNextGraphMutation = true;
      await expectLater(
        host.backend.apply(initial.withBand(1, 4)),
        throwsStateError,
      );
      expect(host.filters, verifiedFilters);
    },
  );

  test(
    'flat curve bypasses audio graph while manual preamp remains active',
    () async {
      final host = _FilterHost();
      await host.backend.apply(EqualizerSettings(enabled: true, preampDb: -3));
      expect(host.commands, isEmpty);
      expect(host.preampDb, -3);
      expect(host.filters, ['@replaygain:volume=volume=0.8']);
      await host.backend.apply(EqualizerSettings(preampDb: -3));
      expect(host.commands, isEmpty);
      expect(host.preampDb, 0);
    },
  );

  test('introducing boosts attenuates before filter mutation', () async {
    final host = _FilterHost();
    await host.backend.apply(EqualizerSettings(enabled: true).withBand(0, 4));
    expect(host.events, ['preamp:-4.0', 'add-format', 'add', 'preamp:-4.0']);
    host.events.clear();
    await host.backend.apply(
      EqualizerSettings(enabled: true).withBand(0, 4).withBand(1, 2),
    );
    expect(host.events, ['preamp:-6.0', 'add', 'preamp:-6.0']);
  });

  test(
    'cuts and disabling raise volume only after removing the boosts',
    () async {
      final host = _FilterHost();
      await host.backend.apply(EqualizerSettings(enabled: true).withBand(0, 4));
      host.events.clear();
      await host.backend.apply(
        EqualizerSettings(enabled: true).withBand(0, -2),
      );
      expect(host.events, ['preamp:-4.0', 'add', 'preamp:0.0']);
      await host.backend.apply(EqualizerSettings(enabled: true).withBand(0, 4));
      host.events.clear();
      await host.backend.apply(EqualizerSettings());
      expect(host.events, [
        'preamp:-4.0',
        'remove',
        'remove-format',
        'preamp:0.0',
      ]);
      expect(host.preampDb, 0);
    },
  );

  test(
    'volume failure before adding a graph restores both old values',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      final filters = List.of(host.filters);
      host.failPreampRequest = host.preampRequests.length + 1;
      await expectLater(
        host.backend.apply(initial.withBand(1, 4)),
        throwsStateError,
      );
      expect(host.filters, filters);
      expect(host.preampDb, initial.effectivePreampDb);
    },
  );

  test(
    'volume failure after adding a graph restores both old values',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      final filters = List.of(host.filters);
      host.failPreampRequest = host.preampRequests.length + 2;
      await expectLater(
        host.backend.apply(initial.withBand(1, 4)),
        throwsStateError,
      );
      expect(host.filters, filters);
      expect(host.preampDb, initial.effectivePreampDb);
    },
  );

  test(
    'failed replacement restores graph before raising prior preamp',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      await host.backend.apply(initial);
      host.events.clear();
      host.rejectNext = true;
      await expectLater(
        host.backend.apply(initial.withBand(1, 4)),
        throwsStateError,
      );
      expect(host.events, [
        'preamp:-6.0',
        'add',
        'preamp:-6.0',
        'add',
        'preamp:-2.0',
      ]);
    },
  );

  test(
    'unconfirmed rollback does not raise volume over an unknown graph',
    () async {
      final host = _FilterHost();
      final initial = EqualizerSettings(enabled: true).withBand(0, 2);
      final target = initial.withBand(1, 4);
      await host.backend.apply(initial);
      host.events.clear();
      host.failReadAfterNextGraphMutation = true;
      host.rejectRollbackAfterReadFailure = true;
      await expectLater(
        host.backend.apply(target),
        throwsA(isA<EqualizerStateUnknownException>()),
      );
      // Native accepted the target, but neither its verification nor rollback
      // completed. Its state is unknown to the controller; keep attenuation at
      // the safer target level, rather than restoring the louder prior preamp.
      expect(
        host.filters.last,
        endsWith(MpvEqualizerBackend.buildFilterGraph(target)!),
      );
      expect(host.preampDb, target.effectivePreampDb);
      expect(host.events, ['preamp:-6.0', 'add', 'preamp:-6.0', 'add']);
      host.rejectRollbackAfterReadFailure = false;
      await host.backend.apply(EqualizerSettings());
      expect(host.filters, ['@replaygain:volume=volume=0.8']);
      expect(host.preampDb, 0);
    },
  );
}
