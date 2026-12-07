import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:tuneberth/app/app_account_commands.dart';
import 'package:tuneberth/app/app_gateway_commands.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _track = MusicTrack(
  id: '115:fixture-track',
  sourceId: 'fixture-track',
  title: 'Fixture',
  sourceType: MusicSourceType.cloud115,
  pickCode: 'fixture-pick-code',
);
final _source = PlaybackSource(
  trackId: _track.id,
  uri: Uri.parse('https://fixture.invalid/audio'),
);

final class _Gateway implements Cloud115Gateway {
  @override
  int sessionEpoch = 7;
  final calls = <String>[];
  final parameters = <String, List<Object?>>{};
  Completer<void>? gate;
  void Function(String operation)? onEnter;
  Object? synchronousFailure;
  Future<Object?>? lastOperation;

  void _sync(String name, List<Object?> arguments) {
    calls.add(name);
    parameters[name] = arguments;
    onEnter?.call(name);
    if (synchronousFailure case final failure?) throw failure;
  }

  Future<T> _call<T>(String name, List<Object?> arguments, T value) {
    _sync(name, arguments);
    final operation = gate?.future.then((_) => value) ?? Future.value(value);
    lastOperation = operation;
    return operation;
  }

  @override
  void registerKnownTrack(MusicTrack track) => _sync('register', [track]);
  @override
  void invalidateDownloadCache([String? trackId]) =>
      _sync('invalidate', [trackId]);
  @override
  Future<List<MusicTrack>> listTracks(String directoryId) =>
      _call('listTracks', [directoryId], [_track]);
  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) => _call('listProgress', [directoryId, onProgress, isCancelled], [_track]);
  @override
  Future<List<CloudFolder>> listFolders(String parentId) => _call(
    'listFolders',
    [parentId],
    const [CloudFolder(id: 'folder', parentId: '0', name: 'Fixture')],
  );
  @override
  Future<MusicTrack> getTrack(String trackId) =>
      _call('getTrack', [trackId], _track);
  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) => _call('enrichTrack', [track, isCancelled], track);
  @override
  Future<List<MusicTrack>> enrichTracks(
    List<MusicTrack> tracks, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) => _call('enrichTracks', [tracks, isCancelled, onProgress], tracks);
  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) => _call('resolve', [trackId, pickCode, forceRefresh], _source);
}

final class _Gate {
  final entered = Completer<void>();
  final _released = Completer<void>();
  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _released.future;
  }

  void open() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Store implements TokenStore {
  AuthTokens? tokens = const AuthTokens(
    accessToken: 'initial-access',
    refreshToken: 'initial-refresh',
  );
  final writing = _Gate();
  var writes = 0;
  var clears = 0;
  @override
  Future<AuthTokens?> read() async => tokens;
  @override
  Future<void> write(AuthTokens value) async {
    writes++;
    tokens = value;
    await writing.hold();
  }

  @override
  Future<void> clear() async {
    clears++;
    tokens = null;
  }
}

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient(
          (_) async => throw StateError('Unexpected HTTP'),
        ),
        minRequestInterval: Duration.zero,
      );
  final pages = <(String, int)>[];
  var refreshes = 0;
  late Future<Open115FilePage> Function(String token, int offset) onFiles;
  @override
  Future<Cloud115User> getUserInfo(String accessToken) async =>
      const Cloud115User(userId: 'fixture-user', userName: 'Fixture');
  @override
  Future<AuthTokens> refreshToken(String refreshToken) async {
    refreshes++;
    return const AuthTokens(
      accessToken: 'rotated-access',
      refreshToken: 'rotated-refresh',
    );
  }

  @override
  Future<Open115FilePage> getFiles({
    required String accessToken,
    String cid = '0',
    int limit = 200,
    int offset = 0,
    bool asc = true,
    bool showDir = true,
    String type = '',
    String orderBy = 'file_name',
  }) {
    pages.add((accessToken, offset));
    return onFiles(accessToken, offset);
  }
}

Open115FilePage _page(int offset, {required bool folder}) => Open115FilePage(
  items: [
    Open115FileItem(
      fileId: 'item-$offset',
      parentId: '0',
      fileName: folder ? 'Folder $offset' : 'Track $offset.mp3',
      isDirectory: folder,
      extension: folder ? '' : 'mp3',
      pickCode: 'pick-$offset',
    ),
  ],
  totalCount: 2,
  offset: offset,
  limit: 1,
);

Future<Object?> _outcome<T>(Future<T> operation) async {
  try {
    return await operation;
  } catch (error) {
    return error;
  }
}

void main() {
  test(
    'retirement is pure and rejects every new synchronous and async entry',
    () async {
      final raw = _Gateway();
      final gateway = AppGatewayCommands(gateway: raw);
      gateway.beginRetirement();
      gateway.beginRetirement();
      expect(raw.calls, isEmpty);
      expect(() => gateway.registerKnownTrack(_track), throwsStateError);
      expect(() => gateway.invalidateDownloadCache(), throwsStateError);
      await expectLater(gateway.listTracks('0'), throwsStateError);
      await expectLater(gateway.listTracksWithProgress('0'), throwsStateError);
      await expectLater(gateway.listFolders('0'), throwsStateError);
      await expectLater(gateway.getTrack(_track.id), throwsStateError);
      await expectLater(gateway.enrichTrack(_track), throwsStateError);
      await expectLater(gateway.enrichTracks([_track]), throwsStateError);
      await expectLater(gateway.resolvePlayback(_track.id), throwsStateError);
      await gateway.drainAccepted();
      raw.sessionEpoch = 9;
      expect(gateway.sessionEpoch, 9);
      expect(raw.calls, isEmpty);
      // The facade never disposes the raw execution owner.
      await raw.listFolders('still-owned');
      expect(raw.calls, ['listFolders']);
    },
  );

  final actions = <String, Future<Object?> Function(AppGatewayCommands)>{
    'listTracks': (gateway) => gateway.listTracks('root'),
    'listProgress': (gateway) => gateway.listTracksWithProgress('root'),
    'listFolders': (gateway) => gateway.listFolders('parent'),
    'getTrack': (gateway) => gateway.getTrack(_track.id),
    'enrichTrack': (gateway) => gateway.enrichTrack(_track),
    'enrichTracks': (gateway) => gateway.enrichTracks([_track]),
    'resolve': (gateway) => gateway.resolvePlayback(
      _track.id,
      pickCode: 'explicit-pick',
      forceRefresh: true,
    ),
  };
  for (final entry in actions.entries) {
    test(
      'accepted ${entry.key} keeps its exact Future until retirement drain',
      () async {
        final raw = _Gateway()..gate = Completer<void>();
        addTearDown(() {
          if (!raw.gate!.isCompleted) raw.gate!.complete();
        });
        final gateway = AppGatewayCommands(gateway: raw);
        final accepted = entry.value(gateway);
        expect(accepted, same(raw.lastOperation));
        expect(raw.calls, [entry.key]);
        gateway.beginRetirement();
        var drained = false;
        final draining = gateway.drainAccepted();
        expect(gateway.drainAccepted(), same(draining));
        unawaited(draining.then((_) => drained = true));
        await Future<void>.delayed(Duration.zero);
        expect(drained, isFalse);
        expect(raw.calls, [entry.key]);
        raw.gate!.complete();
        await accepted;
        await draining;
        expect(drained, isTrue);
        expect(raw.calls, [entry.key]);
        if (entry.key == 'resolve') {
          expect(raw.parameters['resolve'], [_track.id, 'explicit-pick', true]);
        }
      },
    );
  }

  test(
    'synchronous directives execute immediately and register before reentry',
    () async {
      final raw = _Gateway();
      final gateway = AppGatewayCommands(gateway: raw);
      gateway.invalidateDownloadCache(_track.id);
      expect(raw.calls, ['invalidate']);
      expect(raw.parameters['invalidate'], [_track.id]);
      gateway.invalidateDownloadCache();
      expect(raw.parameters['invalidate'], [null]);
      Future<void>? draining;
      var drained = false;
      raw.onEnter = (operation) {
        expect(operation, 'register');
        gateway.beginRetirement();
        draining = gateway.drainAccepted();
        unawaited(draining!.then((_) => drained = true));
        expect(drained, isFalse);
      };
      gateway.registerKnownTrack(_track);
      expect(raw.parameters['register']!.single, same(_track));
      expect(raw.calls, ['invalidate', 'invalidate', 'register']);
      await draining;
      expect(drained, isTrue);
    },
  );

  test(
    'progress and cancellation callbacks remain exact through retirement',
    () async {
      final raw = _Gateway()..gate = Completer<void>();
      addTearDown(() {
        if (!raw.gate!.isCompleted) raw.gate!.complete();
      });
      final gateway = AppGatewayCommands(gateway: raw);
      final progress = <(int, int)>[];
      var cancelled = false;
      bool isCancelled() => cancelled;
      void onProgress(int first, int second) => progress.add((first, second));
      final listing = gateway.listTracksWithProgress(
        'root',
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
      expect(raw.parameters['listProgress'], [
        'root',
        same(onProgress),
        same(isCancelled),
      ]);
      gateway.beginRetirement();
      expect(isCancelled(), isFalse);
      (raw.parameters['listProgress']![1] as void Function(int, int))(1, 4);
      expect(progress, [(1, 4)]);
      cancelled = true;
      expect((raw.parameters['listProgress']![2] as bool Function())(), isTrue);
      raw.gate!.complete();
      await listing;
      await gateway.drainAccepted();
    },
  );

  test(
    'synchronous progress reentry cannot let drain miss the accepted Future',
    () async {
      final raw = _Gateway()..gate = Completer<void>();
      addTearDown(() {
        if (!raw.gate!.isCompleted) raw.gate!.complete();
      });
      final gateway = AppGatewayCommands(gateway: raw);
      Future<void>? draining;
      var drained = false;
      raw.onEnter = (_) {
        gateway.beginRetirement();
        draining = gateway.drainAccepted();
        unawaited(draining!.then((_) => drained = true));
      };
      final listing = gateway.listTracksWithProgress('root');
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      raw.gate!.complete();
      await listing;
      await draining;
      expect(drained, isTrue);
    },
  );

  test(
    'synchronous gateway failure reaches caller and retires without retry',
    () async {
      final failure = StateError('Fixture gateway failed');
      final raw = _Gateway()..synchronousFailure = failure;
      final gateway = AppGatewayCommands(gateway: raw);
      await expectLater(gateway.listFolders('0'), throwsA(same(failure)));
      await gateway.drainAccepted();
      expect(raw.calls, ['listFolders']);
    },
  );

  test('accepted real folder pagination waits later refresh and token store ACK after account retirement', () async {
    final store = _Store();
    final client = _Client();
    final account = AuthSession(tokenStore: store, client: client);
    final accountView = AppAccountCommands(account: account);
    final raw = Open115Gateway(
      authSession: account,
      client: client,
      pageSize: 1,
    );
    final gateway = AppGatewayCommands(gateway: raw);
    final firstPage = _Gate();
    final secondPage = _Gate();
    client.onFiles = (token, offset) async {
      if (offset == 0) {
        await firstPage.hold();
      } else if (token == 'initial-access') {
        throw const Open115Exception(
          kind: Open115ErrorKind.authExpired,
          message: 'Fixture expired',
        );
      } else {
        await secondPage.hold();
      }
      return _page(offset, folder: true);
    };
    try {
      await account.restore();
      final listing = _outcome(gateway.listFolders('0'));
      await firstPage.entered.future;
      accountView.beginRetirement();
      gateway.beginRetirement();
      await accountView.drainAccepted();
      var drained = false;
      final draining = gateway.drainAccepted();
      unawaited(draining.then((_) => drained = true));
      firstPage.open();
      await store.writing.entered.future;
      expect(drained, isFalse);
      expect(client.refreshes, 1);
      expect(store.writes, 1);
      expect(store.tokens?.accessToken, 'rotated-access');
      await expectLater(accountView.restore(), throwsStateError);
      await expectLater(gateway.listFolders('late'), throwsStateError);
      store.writing.open();
      await secondPage.entered.future;
      expect(drained, isFalse);
      secondPage.open();
      final folders = await listing;
      expect(
        folders,
        isA<List<CloudFolder>>().having((value) => value.length, 'length', 2),
      );
      await draining;
      await account.drainForRetirement();
      expect(client.pages, [
        ('initial-access', 0),
        ('initial-access', 1),
        ('rotated-access', 1),
      ]);
      expect(store.clears, 0);
    } finally {
      firstPage.open();
      secondPage.open();
      store.writing.open();
      await gateway.drainAccepted();
      await account.drainForRetirement();
      raw.dispose();
      account.dispose();
      client.dispose();
    }
  });

  test(
    'real paginated scan preserves explicit user cancellation without replay',
    () async {
      final store = _Store();
      final client = _Client();
      final account = AuthSession(tokenStore: store, client: client);
      final raw = Open115Gateway(
        authSession: account,
        client: client,
        pageSize: 1,
      );
      final gateway = AppGatewayCommands(gateway: raw);
      final firstPage = _Gate();
      var cancelled = false;
      client.onFiles = (_, offset) async {
        await firstPage.hold();
        return _page(offset, folder: false);
      };
      try {
        await account.restore();
        final listing = _outcome(
          gateway.listTracksWithProgress('0', isCancelled: () => cancelled),
        );
        await firstPage.entered.future;
        gateway.beginRetirement();
        expect(cancelled, isFalse);
        var drained = false;
        final draining = gateway.drainAccepted();
        unawaited(draining.then((_) => drained = true));
        cancelled = true;
        expect(drained, isFalse);
        firstPage.open();
        expect(
          await listing,
          isA<Open115Exception>().having(
            (error) => error.kind,
            'kind',
            Open115ErrorKind.cancelled,
          ),
        );
        await draining;
        expect(client.pages, [('initial-access', 0)]);
        expect(client.refreshes, 0);
        expect(store.writes, 0);
        expect(store.clears, 0);
      } finally {
        firstPage.open();
        store.writing.open();
        await gateway.drainAccepted();
        await account.drainForRetirement();
        raw.dispose();
        account.dispose();
        client.dispose();
      }
    },
  );
}
