import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Real platform cache plus deterministic durable acknowledgement failures.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

final class _RestoreStore extends InMemorySharedPreferencesStore {
  _RestoreStore() : super.empty();

  Future<bool?> Function(String key, Object? value)? onWrite;
  final writes = <String>[];
  bool failReads = false;

  Future<bool> _write(
    String key,
    Object? value,
    Future<bool> Function() persist,
  ) async {
    writes.add(key);
    return await onWrite?.call(key, value) ?? await persist();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _write(key, value, () => super.setValue(valueType, key, value));

  @override
  Future<bool> remove(String key) => _write(key, null, () => super.remove(key));

  @override
  Future<Map<String, Object>> getAll() {
    if (failReads) throw StateError('private platform read error');
    return super.getAll();
  }
}

PlaybackSessionSnapshot _session({Duration? position}) =>
    PlaybackSessionSnapshot(
      queueIds: ['restore:a', 'restore:b', 'restore:a'],
      currentIndex: 2,
      position: position ?? const Duration(milliseconds: 12001),
      nextUpIds: ['restore:b'],
      shuffle: PlaybackShuffleSnapshot(
        historyIds: ['restore:b', 'restore:a'],
        cursor: 1,
        remainingIds: ['restore:b'],
      ),
    );

AppPreferencesSnapshot _target({
  double volume = 0.4,
  double rate = 1.25,
  String mode = 'shuffle',
  Map<String, int> offsets = const {'restore:a': 1250, 'restore:b': -500},
  PlaybackSessionSnapshot? session,
  bool clearSession = false,
  CrossfadeSettings crossfade = const CrossfadeSettings(enabled: true),
}) => AppPreferencesSnapshot(
  themeMode: ThemeMode.light,
  volume: volume,
  muted: true,
  playbackMode: mode,
  playbackRate: rate,
  equalizer: EqualizerSettings(enabled: true).withBand(2, -4),
  replayGain: ReplayGainSettings(mode: ReplayGainMode.album, preampDb: 2),
  crossfade: crossfade,
  lyricOffsetsMs: offsets,
  playbackSession: clearSession ? null : session ?? _session(),
);

void _expectTarget(
  AppPreferencesSnapshot actual,
  AppPreferencesSnapshot target,
) {
  expect(actual.themeMode, target.themeMode);
  expect(actual.volume, target.volume);
  expect(actual.muted, target.muted);
  expect(actual.playbackMode, target.playbackMode);
  expect(actual.playbackRate, target.playbackRate);
  expect(actual.equalizer, target.equalizer);
  expect(actual.replayGain, target.replayGain);
  expect(actual.crossfade, target.crossfade);
  expect(actual.lyricOffsetsMs, target.lyricOffsetsMs);
  expect(actual.playbackSession?.encode(), target.playbackSession?.encode());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _RestoreStore store;
  late AppPreferences preferences;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _RestoreStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
  });

  test(
    'applies complete portable target while excluded state stays intact',
    () async {
      final raw = await SharedPreferences.getInstance();
      await preferences.setOpen115AppId('12345');
      await preferences.setOpen115Root(cid: 'folder-id', name: '原目录');
      await preferences.setLocalFolders(['/private/original']);
      await preferences.setAudioOutputDevice('original-device');
      await preferences.setOfflineDirectoryJson('original-download-operation');
      await preferences.setOfflineStorageQuotaBytes(1234567);
      await raw.setString('unrelated.owner_state', 'opaque-owner-state');
      final excluded = {for (final key in raw.getKeys()) key: raw.get(key)};
      store.writes.clear();
      final target = _target();
      await preferences.applySnapshot(target);
      _expectTarget(await preferences.exportSnapshot(), target);
      for (final entry in excluded.entries) {
        expect(raw.get(entry.key), entry.value, reason: entry.key);
      }
      expect(store.writes, hasLength(10));
      expect(store.writes.any((key) => key.contains('open115')), isFalse);
      expect(store.writes.any((key) => key.contains('offline')), isFalse);
      expect(store.writes.any((key) => key.contains('audio_device')), isFalse);
    },
  );

  test(
    'reapplying a durable target is idempotent and clears absent session',
    () async {
      final target = _target();
      await preferences.applySnapshot(target);
      await preferences.applySnapshot(target);
      _expectTarget(await preferences.exportSnapshot(), target);
      expect(preferences.muted, isTrue); // Never toggled on the second attempt.
      expect(preferences.playbackSession!.queueIds, [
        'restore:a',
        'restore:b',
        'restore:a',
      ]);
      final cleared = _target(clearSession: true, offsets: {});
      await preferences.applySnapshot(cleared);
      await preferences.applySnapshot(cleared);
      _expectTarget(await preferences.exportSnapshot(), cleared);
    },
  );

  test(
    'restores an exact sub-millisecond session through durable storage',
    () async {
      final target = _target(
        session: _session(position: const Duration(microseconds: 12001007)),
      );
      await preferences.applySnapshot(target);
      // Reconstruct the wrapper after a platform reload to prove the precision
      // survives storage, rather than only the target DTO or optimistic cache.
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      final reopened = AppPreferences.fromSharedPreferences(raw);
      final snapshot = await reopened.exportSnapshot();
      _expectTarget(snapshot, target);
      expect(snapshot.playbackSession!.position.inMicroseconds, 12001007);
    },
  );

  for (final throwsWrite in [false, true]) {
    test(
      'failed mid-target keeps confirmed prefix for journal recovery ($throwsWrite)',
      () async {
        final target = _target();
        store.onWrite = (key, _) async {
          if (key.endsWith('tuneberth.playback.rate')) {
            if (throwsWrite) throw StateError('private target path /fixture');
            return false;
          }
          return null;
        };
        await expectLater(
          preferences.applySnapshot(target),
          throwsA(
            isA<AppPreferencesRestoreException>().having(
              (error) => error.message,
              'safe failure',
              isNot(contains('/fixture')),
            ),
          ),
        );
        expect(store.writes, hasLength(5));
        expect(preferences.themeMode, ThemeMode.light);
        expect(preferences.volume, 0.4);
        expect(preferences.muted, isTrue);
        expect(preferences.playbackMode, 'shuffle');
        expect(preferences.playbackRate, 1);
        expect(preferences.equalizer.enabled, isFalse);
        // A new explicit recovery lease replays final values, not the original
        // user command. No automatic retry ran after the failed acknowledgement.
        store.onWrite = null;
        await preferences.applySnapshot(target);
        _expectTarget(await preferences.exportSnapshot(), target);
        expect(store.writes, hasLength(15));
      },
    );
  }

  test(
    'true ACK without durable change is failure and is not replayed',
    () async {
      store.onWrite = (_, _) async => true;
      await expectLater(
        preferences.applySnapshot(_target()),
        throwsA(isA<AppPreferencesRestoreException>()),
      );
      expect(store.writes, hasLength(1));
      expect(preferences.themeMode, ThemeMode.dark);
    },
  );

  test(
    'unconfirmed reload failure keeps prior fallback until recovery can read',
    () async {
      await preferences.setVolume(0.2);
      store.writes.clear();
      store.onWrite = (key, _) async {
        if (key.endsWith('tuneberth.playback.volume')) {
          store.failReads = true;
          return false;
        }
        return null;
      };
      await expectLater(
        preferences.applySnapshot(_target()),
        throwsA(isA<AppPreferencesRestoreException>()),
      );
      expect(preferences.volume, 0.2);
      expect(store.writes, hasLength(2));
      await expectLater(preferences.applySnapshot(_target()), throwsStateError);
      expect(store.writes, hasLength(2));
      store.failReads = false;
      store.onWrite = null;
      await preferences.applySnapshot(_target());
      _expectTarget(await preferences.exportSnapshot(), _target());
    },
  );

  test(
    'restore lease spans database work and excludes later wrapper writes',
    () async {
      final alias = AppPreferences.fromSharedPreferences(
        await SharedPreferences.getInstance(),
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final restoring = preferences.withRestoreAccess((access) async {
        expect(access.snapshot().volume, 0.7);
        entered.complete();
        await release.future; // Database preview CAS and receipt commit.
        await access.apply(_target());
        return access.snapshot();
      });
      await entered.future;
      var laterFinished = false;
      final later = alias.setVolume(0.9).then((_) => laterFinished = true);
      await Future<void>.delayed(Duration.zero);
      expect(laterFinished, isFalse);
      expect(store.writes, isEmpty);
      release.complete();
      _expectTarget(await restoring, _target());
      await later;
      expect(preferences.volume, 0.9);
      expect(store.writes, hasLength(11));
    },
  );

  test(
    'accepted unawaited apply drains before queue release and expires access',
    () async {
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
      late AppPreferencesRestoreAccess retained;
      var restoreFinished = false;
      final restoring = preferences
          .withRestoreAccess((access) async {
            retained = access;
            unawaited(access.apply(_target()));
          })
          .then((_) => restoreFinished = true);
      await entered.future;
      await Future<void>.delayed(Duration.zero);
      expect(restoreFinished, isFalse);
      expect(
        () => retained.snapshot(),
        throwsA(isA<AppPreferencesRestoreException>()),
      );
      release.complete();
      await restoring;
      _expectTarget(await preferences.exportSnapshot(), _target());
      expect(
        () => retained.apply(_target()),
        throwsA(isA<AppPreferencesRestoreException>()),
      );
    },
  );

  test(
    'unawaited write failure still fails outer restore without late writes',
    () async {
      store.onWrite = (_, _) async => false;
      await expectLater(
        preferences.withRestoreAccess((access) async {
          unawaited(access.apply(_target()));
        }),
        throwsA(isA<AppPreferencesRestoreException>()),
      );
      expect(store.writes, hasLength(1));
      store.onWrite = null;
      await preferences.setVolume(0.6);
      expect(preferences.volume, 0.6);
    },
  );

  test(
    'lease claims target synchronously and blocks optimistic snapshot reads',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      late AppPreferencesRestoreAccess current;
      store.onWrite = (_, _) async {
        if (!entered.isCompleted) {
          expect(
            () => current.apply(_target()),
            throwsA(isA<AppPreferencesRestoreException>()),
          );
          entered.complete();
          await release.future;
        }
        return null;
      };
      final restoring = preferences.withRestoreAccess((access) async {
        current = access;
        final applying = access.apply(_target());
        expect(
          () => access.snapshot(),
          throwsA(isA<AppPreferencesRestoreException>()),
        );
        await applying;
      });
      await entered.future;
      release.complete();
      await restoring;
      _expectTarget(await preferences.exportSnapshot(), _target());
    },
  );

  test(
    'AppID delegation remains immediate while restore lease is reserved',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      var delegated = false;
      preferences.delegateOpen115AppIdWrites((_) async => delegated = true);
      final restoring = preferences.withRestoreAccess((access) async {
        entered.complete();
        await release.future;
        await access.apply(_target());
      });
      await entered.future;
      final savingId = preferences.setOpen115AppId('12345');
      expect(delegated, isTrue);
      await savingId;
      expect(store.writes, isEmpty);
      release.complete();
      await restoring;
    },
  );

  final invalidTargets = <String, AppPreferencesSnapshot Function()>{
    'NaN volume': () => _target(volume: double.nan),
    'out of range volume': () => _target(volume: 1.1),
    'unknown mode': () => _target(mode: 'private-future-mode'),
    'out of range rate': () => _target(rate: 4),
    'invalid crossfade': () =>
        _target(crossfade: const CrossfadeSettings(duration: Duration.zero)),
    'empty lyric identity': () => _target(offsets: {'': 5}),
    'oversized lyric offset': () => _target(offsets: {'restore:a': 30001}),
    'too many lyric offsets': () =>
        _target(offsets: {for (var i = 0; i < 2001; i++) 'track:$i': 1}),
    'invalid session index': () => _target(
      session: PlaybackSessionSnapshot(
        queueIds: ['a'],
        currentIndex: 1,
        position: Duration.zero,
      ),
    ),
    'invalid session relation': () => _target(
      session: PlaybackSessionSnapshot(
        queueIds: ['a'],
        currentIndex: 0,
        position: Duration.zero,
        nextUpIds: ['other'],
      ),
    ),
    'negative session position': () =>
        _target(session: _session(position: const Duration(microseconds: -1))),
    'oversized session position': () => _target(
      session: _session(position: const Duration(microseconds: 31536000000001)),
    ),
  };
  for (final entry in invalidTargets.entries) {
    test('invalid complete target writes no prefix: ${entry.key}', () async {
      await expectLater(
        preferences.applySnapshot(entry.value()),
        throwsA(isA<AppPreferencesRestoreException>()),
      );
      expect(store.writes, isEmpty);
      expect(preferences.themeMode, ThemeMode.dark);
      expect(preferences.volume, 0.7);
    });
  }
}
