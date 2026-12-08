import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Platform acknowledgement and durable-store fault injection.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

final class _ControlledStore extends InMemorySharedPreferencesStore {
  _ControlledStore() : super.empty();

  Future<bool?> Function(String key, Object? value)? onWrite;
  bool failReads = false;
  final writes = <String>[];
  int active = 0;
  int maxActive = 0;

  Future<bool> _write(
    String key,
    Object? value,
    Future<bool> Function() persist,
  ) async {
    writes.add(key);
    active++;
    if (active > maxActive) maxActive = active;
    try {
      return await onWrite?.call(key, value) ?? await persist();
    } finally {
      active--;
    }
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _write(key, value, () => super.setValue(valueType, key, value));

  @override
  Future<bool> remove(String key) => _write(key, null, () => super.remove(key));

  @override
  Future<Map<String, Object>> getAll() {
    if (failReads) throw StateError('Read unavailable');
    return super.getAll();
  }
}

PlaybackSessionSnapshot _session() => PlaybackSessionSnapshot(
  queueIds: ['local:a', 'local:b', 'local:a'],
  currentIndex: 2,
  position: const Duration(seconds: 12),
  nextUpIds: ['local:b'],
  shuffle: PlaybackShuffleSnapshot(
    historyIds: ['local:b', 'local:a'],
    cursor: 1,
    remainingIds: ['local:b'],
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _ControlledStore store;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store = _ControlledStore();
    SharedPreferencesStorePlatform.instance = store;
  });

  test(
    'portable capture retains full logical settings and queue occurrences',
    () async {
      final prefs = await AppPreferences.load();
      final eq = EqualizerSettings(enabled: true).withBand(3, -4);
      final gain = ReplayGainSettings(mode: ReplayGainMode.album, preampDb: 2);
      const crossfade = CrossfadeSettings(enabled: true);
      await prefs.setThemeMode(ThemeMode.light);
      await prefs.setVolume(0.4);
      await prefs.setMuted(true);
      await prefs.setPlaybackMode('shuffle');
      await prefs.setPlaybackRate(1.25);
      await prefs.setEqualizer(eq);
      await prefs.setReplayGain(gain);
      await prefs.setCrossfade(crossfade);
      await prefs.setLyricOffset('local:a', const Duration(milliseconds: 1250));
      await prefs.setLyricOffset('local:b', const Duration(milliseconds: -500));
      await prefs.setPlaybackSession(_session());
      // Account/device/operation settings are not fields of a portable capture.
      await prefs.setAudioOutputDevice('device-specific-id');
      await prefs.setOfflineDirectoryJson('private-operation-record');
      final snapshot = await prefs.exportSnapshot();
      expect(snapshot.themeMode, ThemeMode.light);
      expect(snapshot.volume, 0.4);
      expect(snapshot.muted, isTrue);
      expect(snapshot.playbackMode, 'shuffle');
      expect(snapshot.playbackRate, 1.25);
      expect(snapshot.equalizer.encode(), eq.encode());
      expect(snapshot.replayGain, gain);
      expect(snapshot.crossfade, crossfade);
      expect(snapshot.lyricOffsetsMs, {'local:a': 1250, 'local:b': -500});
      expect(snapshot.playbackSession!.encode(), _session().encode());
      expect(
        () => snapshot.lyricOffsetsMs['local:a'] = 0,
        throwsUnsupportedError,
      );
      expect(
        () => snapshot.playbackSession!.queueIds.clear(),
        throwsUnsupportedError,
      );
      expect(
        () => snapshot.playbackSession!.shuffle!.historyIds.clear(),
        throwsUnsupportedError,
      );
      await prefs.setLyricOffset('local:a', Duration.zero);
      await prefs.setPlaybackSession(null);
      expect(snapshot.lyricOffsetsMs['local:a'], 1250);
      expect(snapshot.playbackSession!.queueIds, [
        'local:a',
        'local:b',
        'local:a',
      ]);
    },
  );

  test(
    'two wrappers serialize complete lyric updates around a capture',
    () async {
      final first = await AppPreferences.load();
      final second = AppPreferences.fromSharedPreferences(
        await SharedPreferences.getInstance(),
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      store.onWrite = (_, _) async {
        if (!entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        return null;
      };
      final writingA = first.setLyricOffset('a', const Duration(seconds: 1));
      await entered.future;
      final capturing = second.exportSnapshot();
      final writingB = second.setLyricOffset('b', const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(store.writes, hasLength(1));
      release.complete();
      await writingA;
      final snapshot = await capturing;
      await writingB;
      expect(snapshot.lyricOffsetsMs, {'a': 1000});
      expect((await first.exportSnapshot()).lyricOffsetsMs, {
        'a': 1000,
        'b': 2000,
      });
      expect(snapshot.lyricOffsetsMs, {'a': 1000});
      expect(store.maxActive, 1);
    },
  );

  test(
    'remaps saved session occurrences, shuffle, next-up and lyric offsets',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setLyricOffset('local:a', const Duration(milliseconds: 1250));
      await prefs.setLyricOffset('local:b', const Duration(milliseconds: -500));
      await prefs.setLyricOffset(
        '115:current',
        const Duration(milliseconds: 250),
      );
      await prefs.setPlaybackSession(_session());

      await prefs.remapTrackIdentities({'local:a': '115:current'});

      expect(prefs.playbackSession!.queueIds, [
        '115:current',
        'local:b',
        '115:current',
      ]);
      expect(prefs.playbackSession!.currentIndex, 2);
      expect(prefs.playbackSession!.position, const Duration(seconds: 12));
      expect(prefs.playbackSession!.nextUpIds, ['local:b']);
      expect(prefs.playbackSession!.shuffle!.historyIds, [
        'local:b',
        '115:current',
      ]);
      expect((await prefs.exportSnapshot()).lyricOffsetsMs, {
        '115:current': 250,
        'local:b': -500,
      });
    },
  );

  for (final throwWrite in [false, true]) {
    test(
      'failed lyric candidate cannot contaminate a subsequent edit ($throwWrite)',
      () async {
        final prefs = await AppPreferences.load();
        final entered = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        store.onWrite = (_, _) async {
          if (!entered.isCompleted) {
            entered.complete();
            await release.future;
            if (throwWrite) throw StateError('Write unavailable');
            return false;
          }
          return null;
        };
        final failed = expectLater(
          prefs.setLyricOffset('a', const Duration(seconds: 1)),
          throwsStateError,
        );
        await entered.future;
        final succeeding = prefs.setLyricOffset(
          'b',
          const Duration(seconds: 2),
        );
        release.complete();
        await failed;
        await succeeding;
        expect((await prefs.exportSnapshot()).lyricOffsetsMs, {'b': 2000});
        expect(store.writes, hasLength(2));
      },
    );

    test(
      'failed session removal retains the confirmed session ($throwWrite)',
      () async {
        final prefs = await AppPreferences.load();
        await prefs.setPlaybackSession(_session());
        store.onWrite = (_, _) async {
          if (throwWrite) throw StateError('Remove unavailable');
          return false;
        };
        await expectLater(prefs.setPlaybackSession(null), throwsStateError);
        expect(prefs.playbackSession!.encode(), _session().encode());
        expect(
          (await prefs.exportSnapshot()).playbackSession!.encode(),
          _session().encode(),
        );
      },
    );
  }

  test(
    'uncertain cache blocks export and later writes until reload recovers',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setVolume(0.2);
      store.onWrite = (_, _) async => false;
      store.failReads = true;
      await expectLater(prefs.setVolume(0.9), throwsStateError);
      expect(prefs.volume, 0.2);
      final alias = AppPreferences.fromSharedPreferences(
        await SharedPreferences.getInstance(),
      );
      expect(alias.volume, 0.2);
      await expectLater(alias.exportSnapshot(), throwsStateError);
      final calls = store.writes.length;
      await expectLater(
        alias.setLyricOffset('b', const Duration(seconds: 2)),
        throwsStateError,
      );
      expect(store.writes, hasLength(calls));
      store.failReads = false;
      store.onWrite = null;
      await alias.setLyricOffset('b', const Duration(seconds: 2));
      final snapshot = await prefs.exportSnapshot();
      expect(snapshot.volume, 0.2);
      expect(snapshot.lyricOffsetsMs, {'b': 2000});
    },
  );

  test('true acknowledgement without a durable change is rejected', () async {
    final prefs = await AppPreferences.load();
    await prefs.setMuted(false);
    store.onWrite = (_, _) async => true;
    await expectLater(prefs.setMuted(true), throwsStateError);
    expect(prefs.muted, isFalse);
    expect((await prefs.exportSnapshot()).muted, isFalse);
  });

  test(
    'common capture keeps later writers outside its durable point',
    () async {
      final prefs = await AppPreferences.load();
      final alias = AppPreferences.fromSharedPreferences(
        await SharedPreferences.getInstance(),
      );
      await prefs.setVolume(0.3);
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final capture = prefs.withExportSnapshot((snapshot) async {
        entered.complete();
        await release.future; // Represents the database snapshot read.
        expect(prefs.volume, 0.3);
        return snapshot;
      });
      await entered.future;
      var writerFinished = false;
      final writer = alias.setVolume(0.8).then((_) => writerFinished = true);
      await Future<void>.delayed(Duration.zero);
      expect(writerFinished, isFalse);
      expect(store.writes, hasLength(1));
      release.complete();
      expect((await capture).volume, 0.3);
      await writer;
      expect((await alias.exportSnapshot()).volume, 0.8);
    },
  );

  test('a failed common capture releases the queue without replay', () async {
    final prefs = await AppPreferences.load();
    var attempts = 0;
    await expectLater(
      prefs.withExportSnapshot<void>((_) async {
        attempts++;
        throw StateError('snapshot failed');
      }),
      throwsStateError,
    );
    await prefs.setVolume(0.2);
    expect((await prefs.exportSnapshot()).volume, 0.2);
    expect(attempts, 1);
  });

  test(
    'AppID delegation fences immediately while another setting is pending',
    () async {
      final prefs = await AppPreferences.load();
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      store.onWrite = (_, _) async {
        entered.complete();
        await release.future;
        return null;
      };
      final savingVolume = prefs.setVolume(0.4);
      await entered.future;
      var delegated = false;
      prefs.delegateOpen115AppIdWrites((value) async {
        delegated = true;
        expect(value, '12345');
      });
      final savingId = prefs.setOpen115AppId(' 12345 ');
      expect(delegated, isTrue);
      await savingId;
      expect(store.writes, hasLength(1));
      release.complete();
      await savingVolume;
    },
  );

  test('all portable scalar setters reject false acknowledgements', () async {
    final prefs = await AppPreferences.load();
    store.onWrite = (_, _) async => false;
    for (final setter in <Future<void> Function()>[
      () => prefs.setThemeMode(ThemeMode.light),
      () => prefs.setVolume(0.4),
      () => prefs.setMuted(true),
      () => prefs.setPlaybackMode('sequence'),
      () => prefs.setPlaybackRate(1.5),
      () => prefs.setEqualizer(EqualizerSettings(enabled: true)),
      () => prefs.setReplayGain(ReplayGainSettings(mode: ReplayGainMode.track)),
      () => prefs.setCrossfade(const CrossfadeSettings(enabled: true)),
      () => prefs.setPlaybackSession(_session()),
    ]) {
      await expectLater(setter(), throwsStateError);
    }
    expect(store.writes, hasLength(9));
    final snapshot = await prefs.exportSnapshot();
    expect(snapshot.themeMode, ThemeMode.dark);
    expect(snapshot.volume, 0.7);
    expect(snapshot.muted, isFalse);
    expect(snapshot.playbackSession, isNull);
  });

  test(
    'typed snapshot uses safe defaults for malformed stored scalar types',
    () async {
      final raw = await SharedPreferences.getInstance();
      await raw.setInt('tuneberth.theme_mode', 1);
      await raw.setString('tuneberth.playback.volume', 'bad');
      await raw.setInt('tuneberth.playback.muted', 1);
      await raw.setString('tuneberth.playback.mode', 'future-mode');
      await raw.setBool('tuneberth.playback.session', true);
      await raw.setInt('tuneberth.playback.lyric_offsets', 1);
      final snapshot = await AppPreferences.fromSharedPreferences(raw)
          .exportSnapshot();
      expect(snapshot.themeMode, ThemeMode.dark);
      expect(snapshot.volume, 0.7);
      expect(snapshot.muted, isFalse);
      expect(snapshot.playbackMode, 'repeatAll');
      expect(snapshot.playbackSession, isNull);
      expect(snapshot.lyricOffsetsMs, isEmpty);
    },
  );
}
