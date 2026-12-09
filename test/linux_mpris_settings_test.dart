import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Inject real preference write failure at the platform boundary.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/audio_service_media_session.dart';
import 'package:tuneberth/features/playback/data/linux_audio_service_platform.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/recoverable_audio_service_platform.dart';
import 'package:tuneberth/features/playback/data/system_media_session_host.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

class _Bus extends DBusClient {
  _Bus() : super(DBusAddress('unix:path=/unused-mpris-settings'));
  final changes = <Map<String, DBusValue>>[];
  bool failSignals = false;
  @override
  Future<void> registerObject(DBusObject object) async => object.client = this;
  @override
  Future<void> unregisterObject(DBusObject object) async =>
      object.client = null;
  @override
  Future<DBusRequestNameReply> requestName(
    String name, {
    Set<DBusRequestNameFlag> flags = const {},
  }) async => DBusRequestNameReply.primaryOwner;
  @override
  Future<DBusReleaseNameReply> releaseName(String name) async =>
      DBusReleaseNameReply.released;
  @override
  Future<void> emitSignal({
    String? destination,
    required DBusObjectPath path,
    required String interface,
    required String name,
    Iterable<DBusValue> values = const [],
  }) async {
    if (failSignals) throw StateError('D-Bus signal publication rejected');
    if (name == 'PropertiesChanged') {
      changes.add(values.toList()[1].asStringVariantDict());
    }
  }

  @override
  Future<void> close() async {}
}

class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();
  bool failVolume = false;
  bool failMode = false;
  @override
  Future<bool> setValue(String type, String key, Object value) {
    if ((failVolume && key.endsWith('playback.volume')) ||
        (failMode && key.endsWith('playback.mode'))) {
      return Future.value(false);
    }
    return super.setValue(type, key, value);
  }
}

class _Engine extends NoopPlaybackEngine {
  double actualVolume = 1;
  bool actualMuted = false;
  bool failVolume = false;
  Completer<void>? volumeGate;
  Completer<void>? volumeEntered;
  final volumes = <double>[];
  int plays = 0;
  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }

  @override
  Future<void> setVolume(double value) async {
    volumes.add(value);
    if (!(volumeEntered?.isCompleted ?? true)) volumeEntered!.complete();
    await volumeGate?.future;
    if (failVolume) throw StateError('Native volume rejected');
    actualVolume = value;
    await super.setVolume(value);
  }

  @override
  Future<void> setMuted(bool value) async {
    actualMuted = value;
    await super.setMuted(value);
  }
}

class _Callbacks implements AudioHandlerCallbacks {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Settings must bind the graph directly, not look up a delayed handler',
  );
}

class _Gateway implements Cloud115Gateway {
  @override
  int get sessionEpoch => 0;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network ${invocation.memberName}');
}

class _LastRandom implements Random {
  @override
  int nextInt(int max) => max - 1;
  @override
  bool nextBool() => false;
  @override
  double nextDouble() => 0;
}

class _CaptureSession
    implements SystemMediaSession, SystemMediaSettingsPublisher {
  _CaptureSession(this.delegate);
  final AudioServiceMediaSession delegate;
  final bindings = <SystemMediaControls>[];
  @override
  void bindControls(SystemMediaControls controls) {
    bindings.add(controls);
    delegate.bindControls(controls);
  }

  @override
  Future<void> updateMetadata(MusicTrack? track) =>
      delegate.updateMetadata(track);
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) =>
      delegate.updateQueueMetadata(tracks, index);
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) => delegate.updatePlaybackState(
    state,
    canGoNext: canGoNext,
    canGoPrevious: canGoPrevious,
  );
  @override
  Future<void> updatePlaybackSettings(SystemMediaPlaybackSettings settings) =>
      delegate.updatePlaybackSettings(settings);
  @override
  Future<void> dispose() => delegate.dispose();
}

class _Fixture {
  final store = _Store();
  final natives = <LinuxAudioServicePlatform>[];
  final buses = <_Bus>[];
  final engine = _Engine();
  late AppPreferences preferences;
  late RecoverableAudioServicePlatform platform;
  late SystemMediaSessionHost host;
  late _CaptureSession session;
  late PlaybackCoordinator playback;
  Directory? files;
  final extraPlayers = <PlaybackCoordinator>[];
  LinuxMprisPlayer get player => natives.last.player!;
  Future<void> initialize() async {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    platform = RecoverableAudioServicePlatform(
      platform: SystemMediaPlatform.linux,
      delegateFactory: (onError) {
        final bus = _Bus();
        buses.add(bus);
        final native = LinuxAudioServicePlatform(
          clientFactory: () => bus,
          onError: onError,
        );
        natives.add(native);
        return native;
      },
      closeDelegate: (delegate) =>
          (delegate as LinuxAudioServicePlatform).close(),
    );
    platform.setHandlerCallbacks(_Callbacks());
    await platform.configure(
      ConfigureRequest(
        config: AudioServiceConfigMessage(
          androidNotificationChannelName: 'Tuneberth',
        ),
      ),
    );
    session = _CaptureSession(AudioServiceMediaSession(platform: platform));
    host = SystemMediaSessionHost(session: session);
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: _Gateway(),
      preferences: preferences,
      mediaSession: await host.acquire(),
      random: _LastRandom(),
    );
    await settle(
      () =>
          player.getVolume().value == 0.7 &&
          player.getLoopStatus().value == 'Playlist',
    );
  }

  Future<List<MusicTrack>> tracks() async {
    files ??= await Directory.systemTemp.createTemp('mpris-settings-');
    final tracks = <MusicTrack>[];
    for (final name in ['a', 'b', 'c']) {
      final file = await File(p.join(files!.path, '$name.wav'))
          .writeAsBytes([1]);
      tracks.add(
        MusicTrack(
          id: 'local:$name',
          sourceId: name,
          sourceType: MusicSourceType.local,
          title: name,
          filePath: file.path,
        ),
      );
    }
    return tracks;
  }

  Future<void> close() async {
    engine.failVolume = false;
    store.failMode = store.failVolume = false;
    if (engine.volumeGate != null && !engine.volumeGate!.isCompleted) {
      engine.volumeGate!.complete();
    }
    await playback.close();
    for (final other in extraPlayers) {
      await other.close();
    }
    await host.close();
    await engine.dispose();
    await files?.delete(recursive: true);
  }
}

Future<void> settle(bool Function() predicate) async {
  for (var i = 0; i < 100 && !predicate(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(predicate(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Fixture f;
  setUp(() async {
    f = _Fixture();
    await f.initialize();
  });
  tearDown(() => f.close());

  test('Get/GetAll/introspection and PropertiesChanged report application settings', () async {
    await f.playback.setVolume(0.35);
    await f.playback.setSystemLoopMode(SystemMediaLoopMode.none);
    await f.playback.setSystemShuffle(true);
    final props = (await f.player.getAllProperties(
      'org.mpris.MediaPlayer2.Player',
    )).returnValues.single.asStringVariantDict();
    expect(props['Volume'], DBusDouble(0.35));
    expect(props['LoopStatus'], DBusString('None'));
    expect(props['Shuffle'], DBusBoolean(true));
    expect(
      (await f.player.getProperty(
        'org.mpris.MediaPlayer2.Player',
        'Shuffle',
      )).returnValues.single.asVariant(),
      DBusBoolean(true),
    );
    final iface = f.player.introspect().singleWhere(
      (i) => i.name == 'org.mpris.MediaPlayer2.Player',
    );
    expect(
      iface.properties.singleWhere((p) => p.name == 'Shuffle').access,
      DBusPropertyAccess.readwrite,
    );
    expect(f.buses.last.changes.last['Shuffle'], DBusBoolean(true));
    expect(
      f.buses.last.changes.any((p) => p['Volume'] == DBusDouble(0.35)),
      isTrue,
    );
  });

  test(
    'remote volume clamps finite limits, unmutes and refuses non-finite values',
    () async {
      expect(await f.player.setVolume(-0.5), isA<DBusMethodSuccessResponse>());
      expect(f.engine.actualVolume, 0);
      expect(f.preferences.volume, 0);
      expect(await f.player.setVolume(2), isA<DBusMethodSuccessResponse>());
      expect(f.player.getVolume().value, 1);
      await f.playback.toggleMute();
      expect(f.player.getVolume().value, 0);
      expect(await f.player.setVolume(0.45), isA<DBusMethodSuccessResponse>());
      expect(f.playback.muted, isFalse);
      expect(f.engine.actualMuted, isFalse);
      expect(f.preferences.volume, 0.45);
      final count = f.engine.volumes.length;
      for (final bad in [
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(
          (await f.player.setVolume(bad) as DBusMethodErrorResponse).errorName,
          'org.freedesktop.DBus.Error.InvalidArgs',
        );
      }
      expect(f.engine.volumes.length, count);
    },
  );

  test('native rejection leaves old volume and a late acknowledgement is not optimistic', () async {
    f.engine.failVolume = true;
    expect(await f.player.setVolume(0.2), isA<DBusMethodErrorResponse>());
    expect(f.player.getVolume().value, 0.7);
    f.engine.failVolume = false;
    f.engine.volumeGate = Completer<void>();
    f.engine.volumeEntered = Completer<void>();
    var ack = false;
    final change = f.player.setVolume(0.2).then((r) {
      ack = true;
      return r;
    });
    await f.engine.volumeEntered!.future;
    expect(ack, isFalse);
    expect(f.player.getVolume().value, 0.7);
    f.engine.volumeGate!.complete();
    expect(await change, isA<DBusMethodSuccessResponse>());
    expect(f.player.getVolume().value, 0.2);
  });

  test('failed preference ACK reports actual change and same-mode retry saves without resetting it', () async {
    f.store.failVolume = true;
    expect(await f.player.setVolume(0.25), isA<DBusMethodErrorResponse>());
    expect(f.player.getVolume().value, 0.25);
    expect(f.preferences.volume, 0.7);
    f.store.failVolume = false;
    expect(await f.player.setVolume(0.25), isA<DBusMethodSuccessResponse>());
    f.store.failMode = true;
    expect(
      await f.player.setLoopStatus('Track'),
      isA<DBusMethodErrorResponse>(),
    );
    expect(f.playback.mode, PlaybackMode.repeatOne);
    expect(f.preferences.playbackMode, 'repeatAll');
    f.store.failMode = false;
    expect(
      await f.player.setLoopStatus('Track'),
      isA<DBusMethodSuccessResponse>(),
    );
    expect(f.preferences.playbackMode, 'repeatOne');
  });

  test(
    'LoopStatus and Shuffle retain all six combinations and portable settings',
    () async {
      for (final shuffle in [false, true]) {
        expect(
          await f.player.setProperty(
            'org.mpris.MediaPlayer2.Player',
            'Shuffle',
            DBusBoolean(shuffle),
          ),
          isA<DBusMethodSuccessResponse>(),
        );
        for (final loop in ['None', 'Track', 'Playlist']) {
          expect(
            await f.player.setLoopStatus(loop),
            isA<DBusMethodSuccessResponse>(),
          );
          expect(f.player.getLoopStatus().value, loop);
          expect(f.player.getShuffle().value, shuffle);
          final snapshot = await f.preferences.exportSnapshot();
          final decoded = BackupArchiveCodec.decodePreferences(
            BackupArchiveCodec.encodePreferences(snapshot),
          );
          expect(decoded.playbackMode, f.playback.mode.name);
        }
      }
      expect(
        (await f.player.setLoopStatus(
          'Album',
        ) as DBusMethodErrorResponse).errorName,
        'org.freedesktop.DBus.Error.InvalidArgs',
      );
      expect(
        (await f.player.setProperty(
          'org.mpris.MediaPlayer2.Player',
          'Shuffle',
          DBusString('yes'),
        ) as DBusMethodErrorResponse).errorName,
        'org.freedesktop.DBus.Error.InvalidArgs',
      );
    },
  );

  test('shuffle without looping exhausts its bag; track repeat only intercepts automatic next', () async {
    final tracks = await f.tracks();
    await f.playback.setSystemLoopMode(SystemMediaLoopMode.none);
    await f.playback.setSystemShuffle(true);
    await f.playback.playQueue(tracks);
    await f.playback.next(autoAdvance: true);
    expect(f.playback.currentTrack!.id, tracks[2].id);
    expect(f.playback.canGoNext, isTrue);
    await f.playback.next(autoAdvance: true);
    expect(f.playback.currentTrack!.id, tracks[1].id);
    expect(f.playback.canGoNext, isFalse);
    await f.playback.next(autoAdvance: true);
    expect(f.playback.currentTrack!.id, tracks[1].id);
    await f.playback.setSystemLoopMode(SystemMediaLoopMode.track);
    await f.playback.next(autoAdvance: true);
    expect(f.playback.currentTrack!.id, tracks[1].id);
    expect(f.playback.canGoNext, isFalse);
    await f.playback.setSystemLoopMode(SystemMediaLoopMode.playlist);
    expect(f.playback.canGoNext, isTrue);
  });

  test('reconnect replays settings and a retired delegate cannot mutate the current graph', () async {
    await f.player.setVolume(0.4);
    await f.player.setShuffle(true);
    await f.player.setLoopStatus('None');
    final old = f.player;
    await f.platform.reconnect();
    expect(f.player, isNot(same(old)));
    expect(f.player.getVolume().value, 0.4);
    expect(f.player.getLoopStatus().value, 'None');
    expect(f.player.getShuffle().value, isTrue);
    final count = f.engine.volumes.length;
    expect(await old.setVolume(0.9), isA<DBusMethodErrorResponse>());
    expect(await old.setLoopStatus('Track'), isA<DBusMethodErrorResponse>());
    expect(f.engine.volumes.length, count);
    expect(f.playback.mode, PlaybackMode.shuffleOnce);
  });

  test(
    'restored shuffle-once keeps its exhausted history and stays paused',
    () async {
      final tracks = await f.tracks();
      await f.playback.setSystemLoopMode(SystemMediaLoopMode.none);
      await f.playback.setSystemShuffle(true);
      await f.playback.playQueue(tracks);
      await f.playback.next(autoAdvance: true);
      await f.playback.next(autoAdvance: true);
      final selected = f.playback.currentTrack!.id;
      expect(f.playback.canGoNext, isFalse);
      await f.playback.close();
      final nextEngine = _Engine();
      final restored = PlaybackCoordinator(
        engine: nextEngine,
        cloudGateway: _Gateway(),
        mediaSession: await f.host.acquire(),
        preferences: f.preferences,
        random: _LastRandom(),
      );
      f.extraPlayers.add(restored);
      await restored.restoreSession(availableTracks: tracks);
      expect(restored.mode, PlaybackMode.shuffleOnce);
      expect(restored.currentTrack!.id, selected);
      expect(restored.canGoNext, isFalse);
      expect(nextEngine.plays, 0);
      await restored.next(autoAdvance: true);
      expect(restored.currentTrack!.id, selected);
      expect(nextEngine.plays, 0);
      await nextEngine.dispose();
    },
  );

  test(
    'optional signal failure does not suppress native volume or durable save',
    () async {
      f.buses.last.failSignals = true;
      expect(await f.player.setVolume(0.3), isA<DBusMethodSuccessResponse>());
      expect(f.engine.actualVolume, 0.3);
      expect(f.preferences.volume, 0.3);
      expect(f.player.getVolume().value, 0.3);
      expect(f.player.getCanControl().value, isFalse);
      final count = f.engine.volumes.length;
      expect(await f.player.setVolume(0.5), isA<DBusMethodErrorResponse>());
      expect(f.engine.volumes.length, count);
      f.buses.last.failSignals = false;
      await f.platform.republishLatest();
      expect(f.player.getCanControl().value, isTrue);
      expect(f.player.getVolume().value, 0.3);
    },
  );

  test('graph retirement waits an accepted setter and old bindings cannot act on a replacement', () async {
    final binding = f.session.bindings.last;
    f.engine.volumeGate = Completer<void>();
    f.engine.volumeEntered = Completer<void>();
    final changing = f.player.setVolume(0.6);
    await f.engine.volumeEntered!.future;
    final closing = f.playback.close();
    await expectLater(f.host.acquire(), throwsStateError);
    f.engine.volumeGate!.complete();
    await changing;
    await closing;
    final nextEngine = _Engine();
    final next = PlaybackCoordinator(
      engine: nextEngine,
      cloudGateway: _Gateway(),
      mediaSession: await f.host.acquire(),
      preferences: f.preferences,
    );
    f.extraPlayers.add(next);
    await settle(() => f.player.getVolume().value == 0.6);
    final count = nextEngine.volumes.length;
    await expectLater(binding.setVolume!(0.9), throwsStateError);
    await expectLater(
      binding.setLoopMode!(SystemMediaLoopMode.track),
      throwsStateError,
    );
    expect(nextEngine.volumes.length, count);
    expect(next.mode, PlaybackMode.repeatAll);
    await nextEngine.dispose();
  });
}
