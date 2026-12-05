import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'detaching one player leaves a shared account owner and peer usable',
    () async {
      final account = _Account();
      final gateway = _Gateway(account);
      var firstInvalidations = 0;
      var secondInvalidations = 0;
      final first = _dependencies(
        account,
        gateway,
        invalidate: () async => firstInvalidations++,
      );
      final second = _dependencies(
        account,
        gateway,
        invalidate: () async => secondInvalidations++,
      );
      addTearDown(account.dispose);
      addTearDown(second.dispose);

      account.advanceSession();
      expect(firstInvalidations, 1);
      expect(secondInvalidations, 1);
      await first.dispose();
      expect(account.closed, isFalse);
      expect(gateway.closeCalls, 0);

      account.advanceSession();
      expect(firstInvalidations, 1);
      expect(secondInvalidations, 2);
      expect(second.authSession.sessionEpoch, 2);
    },
  );

  test(
    'composition releases only explicitly owned remote connections once',
    () async {
      final account = _Account();
      final gateway = _Gateway(account);
      final dependencies = _dependencies(
        account,
        gateway,
        disposeAccount: account.dispose,
        disposeGateway: gateway.close,
      );

      await dependencies.dispose();
      await dependencies.dispose();
      expect(account.closeCalls, 1);
      expect(gateway.closeCalls, 1);
    },
  );
}

AppDependencies _dependencies(
  _Account account,
  _Gateway gateway, {
  Future<void> Function()? invalidate,
  void Function()? disposeAccount,
  void Function()? disposeGateway,
}) {
  final engine = NoopPlaybackEngine();
  final library = LibraryController(authSession: account);
  final playback = PlaybackCoordinator(engine: engine, cloudGateway: gateway);
  return AppDependencies(
    preferences: null,
    database: null,
    authSession: account,
    open115Gateway: gateway,
    libraryRepository: null,
    libraryController: library,
    playbackEngine: engine,
    playbackCoordinator: playback,
    invalidateCloudPlaybackSources: invalidate,
    disposeAuthSession: disposeAccount,
    disposeCloudGateway: disposeGateway,
  );
}

/// Deliberately offers no token store, refresh method or authenticated callback.
class _Account extends ChangeNotifier implements Cloud115Account {
  @override
  int? get authorizationGeneration => null;

  bool closed = false;
  int closeCalls = 0;
  int _epoch = 0;

  void advanceSession() {
    _epoch++;
    notifyListeners();
  }

  @override
  int get sessionEpoch => _epoch;
  @override
  bool get isConnected => false;
  @override
  AuthStatus get status => AuthStatus.disconnected;
  @override
  Cloud115User? get user => null;

  @override
  void dispose() {
    closed = true;
    closeCalls++;
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Gateway extends Fake implements Cloud115Gateway {
  _Gateway(this.account);
  final Cloud115Account account;
  int closeCalls = 0;

  @override
  int get sessionEpoch => account.sessionEpoch;

  void close() => closeCalls++;
}
