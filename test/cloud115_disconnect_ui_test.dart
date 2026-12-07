import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/features/settings/presentation/cloud115_account_actions.dart';
import 'package:tuneberth/features/settings/presentation/settings_page.dart';

final class _Store implements TokenStore {
  AuthTokens? _stored = const AuthTokens(
    accessToken: 'fixture',
    refreshToken: '',
  );

  int clears = 0;
  bool fail = false;
  Completer<void>? gate;

  @override
  Future<AuthTokens?> read() async => _stored;

  @override
  Future<void> write(AuthTokens tokens) async => _stored = tokens;

  @override
  Future<void> clear() async {
    clears++;
    await gate?.future;
    if (fail) throw StateError('private-storage-error-fixture');
    _stored = null;
  }
}

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient(
          (_) async => throw StateError('Unexpected request'),
        ),
      );

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async =>
      const Cloud115User(userId: 'fixture', userName: '测试账号');
}

final _disconnect = find.byKey(const ValueKey('disconnect-115-button'));
final _retry = find.byKey(const ValueKey('retry-disconnect-115-button'));
final _connect = find.byKey(const ValueKey('connect-115-button'));

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 300 && !ready(); i++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(
    ready(),
    isTrue,
    reason: 'Account operation did not reach its expected state',
  );
  await tester.pump();
}

void main() {
  late _Store store;
  late _Client client;
  late Cloud115Account session;
  late AppDependencies deps;
  var clears = 0;
  var connects = 0;
  Future<void> Function()? beforeLibraryClear;
  var fontsLoaded = false;
  final boundary = GlobalKey();

  Future<void> loadCaptureFonts(WidgetTester tester) async {
    if (fontsLoaded || Platform.environment['TUNEBERTH_CAPTURE_DIR'] == null) {
      return;
    }
    await tester.runAsync(() async {
      await (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
      final file = File('C:/Windows/Fonts/msyh.ttc');
      if (await file.exists()) {
        await (FontLoader('Microsoft YaHei')..addFont(
              Future.value(ByteData.sublistView(await file.readAsBytes())),
            ))
            .load();
        fontsLoaded = true;
      }
    });
  }

  Widget host({bool light = false, bool realSettings = false}) {
    final theme = light ? AppTheme.light : AppTheme.dark;
    return RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: fontsLoaded
            ? theme.copyWith(
                textTheme: theme.textTheme.apply(fontFamily: 'Microsoft YaHei'),
              )
            : theme,
        home: Scaffold(
          body: realSettings
              ? SettingsPage(
                  themeMode: light ? ThemeMode.light : ThemeMode.dark,
                  onThemeModeChanged: (_) {},
                  authSession: session,
                  open115Gateway: deps.open115Gateway,
                  libraryController: deps.libraryController,
                  playbackCoordinator: deps.playbackCoordinator,
                )
              : SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: AnimatedBuilder(
                          animation: session,
                          builder: (context, _) => Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '音乐来源',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              const SizedBox(height: 8),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.cloud_outlined),
                                title: const Text('115 网盘'),
                                subtitle: Text(
                                  session.isDisconnecting
                                      ? '正在清除本机登录信息…'
                                      : session.errorMessage ??
                                            (session.isConnected
                                                ? '已连接：测试账号'
                                                : '尚未连接账号'),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(
                                  left: 40,
                                  bottom: 8,
                                ),
                                child: Cloud115AccountActions(
                                  authSession: session,
                                  isSyncing: false,
                                  onConnect: () => connects++,
                                  onPickFolder: () {},
                                  onSync: () {},
                                  clearCloudData: () async {
                                    clears++;
                                    await beforeLibraryClear?.call();
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Future<void> capture(WidgetTester tester, String name) async {
    final directory = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (directory == null) return;
    await tester.pumpAndSettle();
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        await Directory(directory).create(recursive: true);
        await File('$directory/$name.png')
            .writeAsBytes(bytes.buffer.asUint8List(), flush: true);
      } finally {
        image.dispose();
      }
    });
  }

  setUp(() async {
    store = _Store();
    client = _Client();
    deps = AppDependencies.createInMemory(
      tokenStore: store,
      open115Client: client,
    );
    session = deps.authSession;
    await session.restore();
    clears = 0;
    connects = 0;
    beforeLibraryClear = null;
  });

  void registerCleanup(WidgetTester tester) {
    addTearDown(() async {
      final gate = store.gate;
      if (gate != null && !gate.isCompleted) gate.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      var done = false;
      Object? failure;
      StackTrace? failureStack;
      // Account persistence Futures were created in the widget's FakeAsync
      // zone. Pump their final listeners before the binding's postTest hook;
      // global tearDown can no longer advance that zone after postTest.
      unawaited(
        deps.dispose().then<void>(
          (_) => done = true,
          onError: (Object error, StackTrace stack) {
            failure = error;
            failureStack = stack;
            done = true;
          },
        ),
      );
      await _until(tester, () => done);
      if (failure != null) {
        Error.throwWithStackTrace(failure!, failureStack!);
      }
    });
  }

  testWidgets(
    'clear failure stays retryable without deleting cloud library or leaking error',
    (tester) async {
      registerCleanup(tester);
      await tester.pumpWidget(host());
      store.fail = true;
      await tester.tap(_disconnect);
      await _until(
        tester,
        () => session.status == AuthStatus.error && !session.isDisconnecting,
      );
      await tester.pumpAndSettle();
      expect(store.clears, 1);
      expect(clears, 0);
      expect(session.disconnectPending, isTrue);
      expect(_retry, findsOneWidget);
      expect(_connect, findsNothing);
      expect(find.textContaining('尚未确认清除登录信息'), findsOneWidget);
      expect(
        find.textContaining('private-storage-error-fixture'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);

      store.fail = false;
      await tester.tap(_retry);
      await _until(tester, () => !session.disconnectPending && clears == 1);
      await tester.pumpAndSettle();
      expect(store.clears, 2);
      expect(clears, 1);
      expect(session.disconnectPending, isFalse);
      expect(_retry, findsNothing);
      expect(_connect, findsOneWidget);
      await tester.tap(_connect);
      expect(connects, 1);
    },
  );

  testWidgets(
    'pending clear disables account actions and deduplicates repeated taps',
    (tester) async {
      registerCleanup(tester);
      final gate = Completer<void>();
      store.gate = gate;
      await tester.pumpWidget(host());
      await tester.tap(_disconnect);
      await _until(tester, () => store.clears == 1);
      expect(find.text('正在断开…'), findsOneWidget);
      expect(tester.widget<OutlinedButton>(_retry).onPressed, isNull);
      expect(_connect, findsNothing);
      expect(find.text('同步网盘'), findsNothing);
      expect(clears, 0);
      await tester.tap(_retry, warnIfMissed: false);
      await tester.pump();
      expect(store.clears, 1);
      gate.complete();
      store.gate = null;
      await _until(tester, () => clears == 1);
      await tester.pumpAndSettle();
      expect(clears, 1);
      expect(_connect, findsOneWidget);
    },
  );

  testWidgets(
    'account controls remain busy until cached library cleanup completes',
    (tester) async {
      registerCleanup(tester);
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      beforeLibraryClear = () => gate.future;
      await tester.pumpWidget(host());
      await tester.tap(_disconnect);
      await _until(tester, () => clears == 1);
      expect(session.disconnectPending, isFalse);
      expect(clears, 1);
      expect(tester.widget<OutlinedButton>(_retry).onPressed, isNull);
      expect(_connect, findsNothing);
      gate.complete();
      await _until(tester, () => _connect.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(_connect, findsOneWidget);
    },
  );

  testWidgets('cloud cleanup failure reports acknowledged logout separately', (
    tester,
  ) async {
    registerCleanup(tester);
    beforeLibraryClear = () async => throw StateError('private-catalog-error');
    await tester.pumpWidget(host());
    await tester.tap(_disconnect);
    await _until(tester, () => clears == 1 && !session.isDisconnecting);
    await tester.pumpAndSettle();
    expect(session.disconnectPending, isFalse);
    expect(await store.read(), isNull);
    expect(_connect, findsOneWidget);
    expect(find.textContaining('账号已断开，但未能清理'), findsOneWidget);
    expect(find.textContaining('private-catalog-error'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'replaced session prevents an old logout from clearing a new library',
    (tester) async {
      registerCleanup(tester);
      final gate = Completer<void>();
      store.gate = gate;
      await tester.pumpWidget(host());
      await tester.tap(_disconnect);
      await _until(tester, () => store.clears == 1);
      final connecting = session.signInWithTokens(
        accessToken: 'new-fixture',
        refreshToken: '',
      );
      gate.complete();
      store.gate = null;
      await _until(tester, () => session.isConnected);
      await tester.pumpAndSettle();
      await connecting;
      await tester.pumpAndSettle();
      expect(session.isConnected, isTrue);
      expect(clears, 0);
      expect(_disconnect, findsOneWidget);
    },
  );

  testWidgets(
    'unmounting does not cancel an accepted revocation or leak its failure',
    (tester) async {
      registerCleanup(tester);
      final gate = Completer<void>();
      store.gate = gate;
      store.fail = true;
      await tester.pumpWidget(host());
      await tester.tap(_disconnect);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      gate.complete();
      store.gate = null;
      await _until(tester, () => !session.isDisconnecting);
      await tester.pumpAndSettle();
      expect(session.disconnectPending, isTrue);
      expect(clears, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final size in [const Size(390, 844), const Size(1280, 900)]) {
    final light = size.width > 600;
    final label = light ? '1280-light' : '390-dark';
    testWidgets('logout failure and retry fit $label', (tester) async {
      registerCleanup(tester);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await loadCaptureFonts(tester);
      await tester.pumpWidget(host(light: light, realSettings: true));
      store.fail = true;
      await tester.tap(_disconnect);
      await _until(
        tester,
        () => session.status == AuthStatus.error && !session.isDisconnecting,
      );
      await tester.pumpAndSettle();
      expect(_retry, findsOneWidget);
      expect(tester.takeException(), isNull);
      await capture(tester, 'logout-failed-$label');
      store.fail = false;
      await tester.tap(_retry);
      await _until(
        tester,
        () => !session.disconnectPending && !session.isDisconnecting,
      );
      await tester.pumpAndSettle();
      expect(_connect, findsOneWidget);
      expect(tester.takeException(), isNull);
      await capture(tester, 'logout-retried-$label');
    });
  }
}
