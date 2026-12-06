import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/android_audio_open.dart';
import 'package:tuneberth/features/library/data/android_audio_inbox_host.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/audio_file_open_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';

const _permanent = MusicTrack(
  id: 'local:saf:permanent',
  sourceId: 'content://test/document/permanent',
  sourceType: MusicSourceType.local,
  title: 'Persistent file',
  filePath: 'content://test/document/permanent',
  fileName: 'permanent.flac',
  extension: 'flac',
);
const _temporary = MusicTrack(
  id: 'local:saf:temporary',
  sourceId: 'content://test/share/temporary',
  sourceType: MusicSourceType.local,
  title: 'Shared once',
  filePath: 'content://test/share/temporary',
  fileName: 'temporary.flac',
  extension: 'flac',
);

class _Inbox extends AndroidAudioOpen {
  final inbox = StreamController<AndroidAudioOpenRequest>(sync: true);
  final acknowledged = <String>[];
  int picks = 0;
  bool failAcknowledgement = false;
  int refreshes = 0;
  int disposals = 0;

  @override
  Stream<AndroidAudioOpenRequest> get requests => inbox.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> acknowledge(String requestId) async {
    if (failAcknowledgement) {
      throw const AndroidAudioOpenException('INBOX_WRITE_FAILED', 'safe');
    }
    acknowledged.add(requestId);
  }

  @override
  Future<void> refresh() async {
    refreshes++;
  }

  @override
  Future<bool> pickAudioFiles() async {
    picks++;
    return false;
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await inbox.close();
    await super.dispose();
  }

  void send(String id, Iterable<MusicTrack> tracks, {bool recovered = false}) {
    inbox.add(
      AndroidAudioOpenRequest(
        id: id,
        action: 'android.intent.action.VIEW',
        uris: [for (final track in tracks) Uri.parse(track.filePath)],
        persistedUris: {Uri.parse(_permanent.filePath)},
        recovered: recovered,
      ),
    );
  }
}

class _Engine extends NoopPlaybackEngine {
  int playCalls = 0;
  Completer<void>? playGate;
  Completer<void>? playReached;

  @override
  Future<void> play() async {
    playCalls++;
    if (!(playReached?.isCompleted ?? true)) playReached!.complete();
    await playGate?.future;
    await super.play();
  }
}

class _Documents extends AndroidSafLibrary {
  final read = <Uri>[];
  Completer<void>? hold;

  @override
  Future<AndroidSafOpenedDocument> readDocument(Uri uri) async {
    read.add(uri);
    await hold?.future;
    if (uri.path.endsWith('/missing')) {
      throw const AndroidSafException('GRANT_DENIED', 'private provider path');
    }
    final persistent = uri.toString() == _permanent.filePath;
    return AndroidSafOpenedDocument(
      uri: uri,
      track: persistent ? _permanent : _temporary,
      persistedRead: persistent,
      seekable: true,
    );
  }

  @override
  Future<void> dispose() async {
    // These tests do not allocate native descriptors or scan operations.
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MusicDatabase database;
  late AppDependencies deps;
  late _Engine engine;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-file-open-');
    database = await MusicDatabase.openInMemory();
    SharedPreferences.setMockInitialValues({});
    final preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    engine = _Engine();
    deps = AppDependencies.createInMemory(
      database: database,
      preferences: preferences,
      playbackEngine: engine,
    );
  });

  tearDown(() async {
    if (engine.playGate != null && !engine.playGate!.isCompleted) {
      engine.playGate!.complete();
    }
    await deps.dispose();
    await directory.delete(recursive: true);
  });

  test(
    'startup selection imports only chosen files and starts ordered queue',
    () async {
      final first = await File('${directory.path}/first.wav').writeAsBytes([0]);
      final second = await File('${directory.path}/second.wav')
          .writeAsBytes([1]);
      await File('${directory.path}/unselected.wav').writeAsBytes([2]);
      await deps.audioFiles.initialize(initialPaths: [second.path, first.path]);
      expect(deps.playbackCoordinator.queue.map((track) => track.filePath), [
        p.normalize(second.path),
        p.normalize(first.path),
      ]);
      expect(deps.playbackCoordinator.isPlaying, isTrue);
      expect(await database.getAllTracks(), hasLength(2));
      expect(deps.libraryController.localFolders, isEmpty);
      expect(deps.audioFiles.notice!.message, contains('2 首'));
      await deps.playbackCoordinator.flushSession();
      expect(deps.preferences!.playbackSession!.queueIds, hasLength(2));
    },
  );

  test(
    'a failed new selection keeps the playing queue and reports safe counts',
    () async {
      final file = await File('${directory.path}/existing.wav')
          .writeAsBytes([0]);
      await deps.audioFiles.openPaths([file.path]);
      final current = deps.playbackCoordinator.currentTrack!.id;
      await deps.audioFiles.openPaths([
        '${directory.path}/missing.wav',
        '${directory.path}/not-audio.txt',
      ]);
      expect(deps.playbackCoordinator.currentTrack!.id, current);
      expect(deps.playbackCoordinator.isPlaying, isTrue);
      expect(deps.audioFiles.notice!.message, isNot(contains(directory.path)));
      expect(deps.audioFiles.notice!.message, contains('无法读取'));
    },
  );

  test(
    'picker cancellation and platform failure do not alter the queue',
    () async {
      var shouldThrow = false;
      final opener = AudioFileOpenController(
        library: deps.libraryController,
        playback: deps.playbackCoordinator,
        picker: () async {
          if (shouldThrow) throw StateError('file:///private/token=secret');
          return [];
        },
      );
      addTearDown(opener.close);
      await opener.pickAndOpen();
      expect(opener.notice, isNull);
      shouldThrow = true;
      await opener.pickAndOpen();
      expect(opener.isOpening, isFalse);
      expect(opener.notice!.message, '无法打开文件选择器，请稍后重试。');
      expect(deps.playbackCoordinator.queue, isEmpty);
    },
  );

  test(
    'competing picker commands share one in-progress native selection',
    () async {
      final selected = Completer<List<String>>();
      var calls = 0;
      final opener = AudioFileOpenController(
        library: deps.libraryController,
        playback: deps.playbackCoordinator,
        picker: () {
          calls++;
          return selected.future;
        },
      );
      addTearDown(opener.close);
      final first = opener.pickAndOpen();
      await opener.pickAndOpen();
      expect(calls, 1);
      expect(opener.isOpening, isTrue);
      selected.complete([]);
      await first;
      expect(opener.isOpening, isFalse);
    },
  );

  test('Android requests keep order, import durable documents and deduplicate request IDs', () async {
    final inbox = _Inbox();
    final documents = _Documents();
    final opener = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: inbox,
      safLibrary: documents,
    );
    addTearDown(opener.close);
    await opener.initialize();
    inbox.send('once', [_temporary, _permanent]);
    inbox.send('once', [_temporary, _permanent]);
    await opener.waitForIdle();
    expect(documents.read, hasLength(2));
    expect(inbox.acknowledged, ['once']);
    expect(deps.playbackCoordinator.queue.map((track) => track.id), [
      _temporary.id,
      _permanent.id,
    ]);
    expect(deps.playbackCoordinator.currentTrack!.isTemporary, isTrue);
    expect((await database.getAllTracks()).map((track) => track.id), [
      _permanent.id,
    ]);
    await deps.playbackCoordinator.flushSession();
    expect(deps.preferences!.playbackSession!.queueIds, [_permanent.id]);
    expect(deps.preferences!.playbackSession!.currentIndex, 0);
    expect(deps.preferences!.playbackSession!.position, Duration.zero);
    expect(await database.getRecentHistory(), isEmpty);
    expect(opener.notice!.message, contains('临时访问权限'));
  });

  test(
    'temporary-only queue is never promised as a restored session',
    () async {
      final inbox = _Inbox();
      final opener = AudioFileOpenController(
        library: deps.libraryController,
        playback: deps.playbackCoordinator,
        androidOpen: inbox,
        safLibrary: _Documents(),
      );
      addTearDown(opener.close);
      await opener.initialize();
      inbox.send('temporary', [_temporary]);
      await opener.waitForIdle();
      await deps.playbackCoordinator.flushSession();
      expect(deps.preferences!.playbackSession, isNull);
      expect(await database.getAllTracks(), isEmpty);
      expect(await database.getRecentHistory(), isEmpty);
      expect(deps.playbackCoordinator.isPlaying, isTrue);
    },
  );

  test(
    'journal recovery imports durable audio without replacing active playback',
    () async {
      final file = await File('${directory.path}/active.wav').writeAsBytes([1]);
      await deps.audioFiles.openPaths([file.path]);
      final activeId = deps.playbackCoordinator.currentTrack!.id;
      final inbox = _Inbox();
      final documents = _Documents();
      final opener = AudioFileOpenController(
        library: deps.libraryController,
        playback: deps.playbackCoordinator,
        androidOpen: inbox,
        safLibrary: documents,
      );
      addTearDown(opener.close);
      await opener.initialize();
      inbox.send('recovered', [_temporary, _permanent], recovered: true);
      await opener.waitForIdle();
      expect(deps.playbackCoordinator.currentTrack!.id, activeId);
      expect(deps.playbackCoordinator.isPlaying, isTrue);
      expect(deps.playbackCoordinator.queue, hasLength(1));
      expect(
        (await database.getAllTracks()).map((track) => track.id),
        contains(_permanent.id),
      );
      expect(
        (await database.getAllTracks()).map((track) => track.id),
        isNot(contains(_temporary.id)),
      );
      expect(opener.notice!.message, contains('已恢复 1 首'));
      expect(opener.notice!.message, contains('重新选择'));
      expect(inbox.acknowledged, ['recovered']);
    },
  );

  test(
    'recovered temporary grant does not become a queue or durable import',
    () async {
      final inbox = _Inbox();
      final opener = AudioFileOpenController(
        library: deps.libraryController,
        playback: deps.playbackCoordinator,
        androidOpen: inbox,
        safLibrary: _Documents(),
      );
      addTearDown(opener.close);
      await opener.initialize();
      inbox.send('expired', [_temporary], recovered: true);
      await opener.waitForIdle();
      expect(deps.playbackCoordinator.queue, isEmpty);
      expect(await database.getAllTracks(), isEmpty);
      expect(opener.notice!.message, contains('权限已失效'));
      expect(inbox.acknowledged, ['expired']);
    },
  );

  test('receipt failure reports confirmation failure without replaying imported audio', () async {
    final inbox = _Inbox()..failAcknowledgement = true;
    final documents = _Documents();
    final opener = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: inbox,
      safLibrary: documents,
    );
    addTearDown(opener.close);
    await opener.initialize();
    inbox.send('receipt', [_permanent]);
    await opener.waitForIdle();
    expect(deps.playbackCoordinator.isPlaying, isTrue);
    expect(opener.notice!.message, contains('收件确认暂未保存'));
    expect(opener.notice!.message, isNot(contains('打开音频失败')));
    inbox.send('receipt', [_permanent]);
    await opener.waitForIdle();
    expect(documents.read, hasLength(1));
    await opener.refreshExternalRequests();
    expect(inbox.refreshes, 1);
  });

  test(
    'rejection notice remains visible after accepted audio finishes',
    () async {
      final inbox = _Inbox();
      final opener = AudioFileOpenController(
        library: deps.libraryController,
        playback: deps.playbackCoordinator,
        androidOpen: inbox,
        safLibrary: _Documents(),
      );
      addTearDown(opener.close);
      await opener.initialize();
      inbox.send('accepted', [_permanent]);
      inbox.inbox.addError(
        const AndroidAudioOpenException('INBOX_FULL', '音频收件箱已满，这次选择未接收；请重新选择。'),
      );
      await opener.waitForIdle();
      expect(deps.playbackCoordinator.isPlaying, isTrue);
      expect(opener.notice!.message, contains('这次选择未接收'));
    },
  );

  test('closing while accepted metadata is pending drains import, playback and receipt', () async {
    final inbox = _Inbox();
    final documents = _Documents()..hold = Completer<void>();
    final opener = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: inbox,
      safLibrary: documents,
    );
    await opener.initialize();
    inbox.send('closing', [_permanent]);
    await Future<void>.delayed(Duration.zero);
    expect(documents.read, hasLength(1));
    var closed = false;
    final closing = opener.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    documents.hold!.complete();
    await closing;
    expect(inbox.acknowledged, ['closing']);
    expect(deps.playbackCoordinator.queue.single.id, _permanent.id);
    expect((await database.getAllTracks()).single.id, _permanent.id);
  });

  test('handled but unconfirmed audio survives graph replacement without another play', () async {
    final inbox = _Inbox()..failAcknowledgement = true;
    final host = AndroidAudioInboxHost(connection: inbox);
    addTearDown(host.close);
    final documents = _Documents();
    final first = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: host.acquire(),
      safLibrary: documents,
    );
    await first.initialize();
    inbox.send('handled-before-rebuild', [_permanent]);
    await first.waitForIdle();
    expect(engine.playCalls, 1);
    expect(first.notice!.message, contains('收件确认暂未保存'));
    await first.close();
    expect(inbox.disposals, 0);

    final second = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: host.acquire(),
      safLibrary: documents,
    );
    addTearDown(second.close);
    await second.initialize();
    inbox.send('handled-before-rebuild', [_permanent]);
    await second.waitForIdle();
    expect(documents.read, hasLength(1));
    expect(engine.playCalls, 1);
    inbox.failAcknowledgement = false;
    await second.refreshExternalRequests();
    expect(inbox.acknowledged, ['handled-before-rebuild']);
    expect(engine.playCalls, 1);
    await second.close();
    await host.close();
    expect(inbox.disposals, 1);
  });

  test('closing drains accepted playback while new inbox work waits for the replacement', () async {
    final inbox = _Inbox();
    final host = AndroidAudioInboxHost(connection: inbox);
    addTearDown(host.close);
    final documents = _Documents();
    final first = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: host.acquire(),
      safLibrary: documents,
    );
    await first.initialize();
    engine.playGate = Completer<void>();
    engine.playReached = Completer<void>();
    inbox.send('accepted-play', [_permanent]);
    await engine.playReached!.future;
    var closed = false;
    final closing = first.close().then((_) => closed = true);
    inbox.send('arrived-during-maintenance', [_temporary]);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(inbox.acknowledged, isEmpty);
    expect(documents.read, hasLength(1));
    expect(host.acquire, throwsStateError);
    engine.playGate!.complete();
    await closing;
    expect(inbox.acknowledged, ['accepted-play']);
    expect(inbox.disposals, 0);
    expect(engine.playCalls, 1);

    engine.playGate = null;
    final second = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      androidOpen: host.acquire(),
      safLibrary: documents,
    );
    addTearDown(second.close);
    await second.initialize();
    await second.waitForIdle();
    expect(inbox.acknowledged, ['accepted-play', 'arrived-during-maintenance']);
    expect(documents.read, hasLength(2));
    expect(engine.playCalls, 2);
    expect(deps.playbackCoordinator.currentTrack!.id, _temporary.id);
  });

  test('a desktop picker completing after close cannot import into the retired graph', () async {
    final picked = Completer<List<String>>();
    final file = await File('${directory.path}/late.wav').writeAsBytes([1]);
    final opener = AudioFileOpenController(
      library: deps.libraryController,
      playback: deps.playbackCoordinator,
      picker: () => picked.future,
    );
    final picking = opener.pickAndOpen();
    var closed = false;
    final closing = opener.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    picked.complete([file.path]);
    await picking;
    await closing;
    expect(await database.getAllTracks(), isEmpty);
    expect(engine.playCalls, 0);
  });
}
