import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_owner_downloads.dart';
import 'package:tuneberth/features/offline/data/offline_owner_endpoint.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/domain/offline_owner_protocol.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _identity = OfflineOwnerIdentity(
  bootId: 'first-boot',
  authorizationGeneration: 4,
  accountId: 'alice',
);

MusicTrack _track(int i) => MusicTrack(
  id: '115:$i',
  sourceId: '$i',
  sourceType: MusicSourceType.cloud115,
  title: '音乐 $i',
  extension: 'flac',
  fileSize: 128,
);

OfflineDownload _entry(int i) => OfflineDownload(
  id: '$i',
  accountId: 'alice',
  track: _track(i),
  status: OfflineDownloadStatus.queued,
  filePath: '/offline/$i.flac',
);

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Owner connection did not settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  test('legacy connections expose no durable catalog capability', () async {
    final endpoint = OfflineOwnerEndpoint(
      downloads: _Downloads()..items = [_entry(1)],
      identity: () => _identity,
    );
    final connection = endpoint.attach();
    final facade = OfflineOwnerDownloads(endpoint.attach());
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await endpoint.close();
    });
    final page = await connection.readPage();
    expect(page.catalogRevision, isNull);
    await connection.releaseSnapshot(page.snapshotId);
    final receipt = await connection.execute(
      OfflineOwnerCommand(
        commandId: 'legacy',
        identity: _identity,
        operation: OfflineOwnerOperation.pause,
        entryId: '1',
      ),
    );
    expect(receipt.catalogRevision, isNull);
    await facade.refresh();
    expect(facade.catalogRevision, isNull);
  });

  test(
    'durable catalog revision is frozen across every snapshot page',
    () async {
      var catalog = 7;
      final source = _Downloads()..items = List.generate(260, _entry);
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
        catalogRevision: () async => catalog,
      );
      final connection = endpoint.attach();
      addTearDown(endpoint.close);
      final first = await connection.readPage();
      catalog = 9;
      source.changed();
      final second = await connection.readPage(
        snapshotId: first.snapshotId,
        offset: 128,
      );
      expect(first.catalogRevision, 7);
      expect(second.catalogRevision, 7);
      await connection.releaseSnapshot(first.snapshotId);
      final fresh = await connection.readPage();
      expect(fresh.catalogRevision, 9);
      await connection.releaseSnapshot(fresh.snapshotId);
    },
  );

  for (final duringCommand in [false, true]) {
    for (final authorityChange in [false, true]) {
      test(
        '${duringCommand ? 'ACK' : 'snapshot'} rejects ${authorityChange ? 'authority' : 'download revision'} changing during its catalog read',
        () async {
          var identity = _identity;
          var armed = true;
          final entered = Completer<void>();
          final release = Completer<void>();
          final source = _Downloads()..items = [_entry(1)];
          final endpoint = OfflineOwnerEndpoint(
            downloads: source,
            identity: () => identity,
            catalogRevision: () async {
              if (armed) {
                entered.complete();
                await release.future;
              }
              return 7;
            },
          );
          final connection = endpoint.attach();
          addTearDown(endpoint.close);
          final reading = expectLater(
            duringCommand
                ? connection.execute(
                    OfflineOwnerCommand(
                      commandId: 'catalog-read',
                      identity: _identity,
                      operation: OfflineOwnerOperation.pause,
                      entryId: '1',
                    ),
                  )
                : connection.readPage(),
            throwsA(isA<OfflineOwnerProtocolException>()),
          );
          await entered.future;
          if (authorityChange) {
            identity = const OfflineOwnerIdentity(
              bootId: 'first-boot',
              authorizationGeneration: 5,
              accountId: 'bob',
            );
          } else {
            source.changed();
          }
          release.complete();
          await reading;
          armed = false;
          // Failed reads never consume a pin, and a changed-authority command
          // was executed once without turning its unconfirmed ACK into replay.
          for (var i = 0; i < 3; i++) {
            final page = await connection.readPage();
            await connection.releaseSnapshot(page.snapshotId);
          }
          expect(source.pauseCalls, duringCommand ? 1 : 0);
        },
      );
    }
  }

  test(
    'catalog reload gates publication and ACK without reloading progress',
    () async {
      var catalog = 4;
      final entered = Completer<void>();
      final release = Completer<void>();
      final reloads = <int>[];
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
        catalogRevision: () async => catalog,
      );
      final facade = OfflineOwnerDownloads(
        endpoint.attach(),
        reloadCatalog: (minimum) async {
          reloads.add(minimum);
          if (minimum == 5) {
            entered.complete();
            await release.future;
          }
        },
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      expect(facade.catalogRevision, 4);
      final confirmed = facade.entries;
      catalog = 5;
      var done = false;
      final pausing = facade.pause('1').then((_) => done = true);
      await entered.future;
      expect(done, isFalse);
      expect(identical(facade.entries, confirmed), isTrue);
      expect(facade.catalogRevision, 4);
      release.complete();
      await pausing;
      expect(facade.entries.single.isPaused, isTrue);
      expect(facade.catalogRevision, 5);
      source.changed();
      await facade.refresh();
      expect(reloads, [4, 5]);
    },
  );

  test(
    'missing, negative, regressing and mixed catalog pages preserve projection',
    () async {
      var catalog = 7;
      var reloads = 0;
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads()..items = List.generate(260, _entry),
        identity: () => _identity,
        catalogRevision: () async => catalog,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(
        transport,
        reloadCatalog: (_) async => reloads++,
      );
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      for (final invalid in <int?>[null, -1, 6]) {
        transport.interceptPage = (page) => _copyPage(
          page,
          catalogRevision: invalid,
          clearCatalogRevision: invalid == null,
        );
        await expectLater(
          facade.refresh(),
          throwsA(isA<OfflineOwnerProtocolException>()),
        );
        expect(identical(facade.entries, confirmed), isTrue);
        expect(facade.catalogRevision, 7);
        expect(facade.connectionState, OfflineConnectionState.unavailable);
      }
      transport.interceptPage = (page) =>
          page.offset == 0 ? page : _copyPage(page, catalogRevision: 8);
      await expectLater(
        facade.refresh(),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      expect(identical(facade.entries, confirmed), isTrue);
      expect(reloads, 1);
      transport.interceptPage = null;
      catalog = -1;
      await expectLater(
        facade.refresh(),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      expect(identical(facade.entries, confirmed), isTrue);
    },
  );

  test(
    'a reload callback requires explicit catalog capability even initially',
    () async {
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads()..items = [_entry(1)],
        identity: () => _identity,
      );
      var reloads = 0;
      final facade = OfflineOwnerDownloads(
        endpoint.attach(),
        reloadCatalog: (_) async => reloads++,
      );
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await expectLater(
        facade.refresh(),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      expect(facade.connectionState, OfflineConnectionState.unavailable);
      expect(facade.entries, isEmpty);
      expect(facade.catalogRevision, isNull);
      expect(reloads, 0);
    },
  );

  test(
    'failed catalog reload keeps the confirmed projection and revision',
    () async {
      var catalog = 7;
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads()..items = [_entry(1)],
        identity: () => _identity,
        catalogRevision: () async => catalog,
      );
      final facade = OfflineOwnerDownloads(
        endpoint.attach(),
        reloadCatalog: (minimum) async {
          if (minimum == 8) throw StateError('catalog read unavailable');
        },
      );
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      catalog = 8;
      await expectLater(facade.refresh(), throwsStateError);
      expect(identical(facade.entries, confirmed), isTrue);
      expect(facade.catalogRevision, 7);
      expect(facade.connectionState, OfflineConnectionState.unavailable);
    },
  );

  test(
    'ACK catalog floor rejects an older snapshot without replaying mutation',
    () async {
      var catalog = 7;
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
        catalogRevision: () async => catalog,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(
        transport,
        reloadCatalog: (_) async {},
      );
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      transport.interceptReceipt = (receipt) => OfflineOwnerReceipt(
        commandId: receipt.commandId,
        identity: receipt.identity,
        revision: receipt.revision,
        catalogRevision: 8,
        value: receipt.value,
      );
      await expectLater(
        facade.pause('1'),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      expect(identical(facade.entries, confirmed), isTrue);
      expect(facade.catalogRevision, 7);
      expect(facade.connectionState, OfflineConnectionState.unavailable);
      catalog = 8;
      await facade.refresh();
      expect(facade.entries.single.isPaused, isTrue);
      expect(facade.catalogRevision, 8);
      expect(source.pauseCalls, 1);
    },
  );

  for (final invalid in <int?>[null, -1, 6]) {
    test(
      'invalid catalog ACK $invalid is unconfirmed and never replayed',
      () async {
        final source = _Downloads()..items = [_entry(1)];
        final endpoint = OfflineOwnerEndpoint(
          downloads: source,
          identity: () => _identity,
          catalogRevision: () async => 7,
        );
        final transport = _Intercept(endpoint.attach());
        final facade = OfflineOwnerDownloads(
          transport,
          reloadCatalog: (_) async {},
        );
        addTearDown(() async {
          await facade.detach();
          facade.dispose();
          await endpoint.close();
        });
        await facade.refresh();
        final confirmed = facade.entries;
        transport.interceptReceipt = (receipt) => OfflineOwnerReceipt(
          commandId: receipt.commandId,
          identity: receipt.identity,
          revision: receipt.revision,
          catalogRevision: invalid,
          value: receipt.value,
        );
        await expectLater(
          facade.pause('1'),
          throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
        );
        await Future<void>.delayed(Duration.zero);
        expect(facade.connectionState, OfflineConnectionState.unavailable);
        expect(identical(facade.entries, confirmed), isTrue);
        expect(facade.catalogRevision, 7);
        expect(source.pauseCalls, 1);
        await facade.refresh();
        expect(facade.entries.single.isPaused, isTrue);
        expect(source.pauseCalls, 1);
      },
    );
  }

  test(
    'a late parallel valid ACK cannot clear another command failure',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
        catalogRevision: () async => 7,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(
        transport,
        reloadCatalog: (_) async {},
      );
      final validReceiptEntered = Completer<void>();
      final validReceiptRelease = Completer<void>();
      final pageRelease = Completer<void>();
      addTearDown(() async {
        if (!validReceiptRelease.isCompleted) validReceiptRelease.complete();
        if (!pageRelease.isCompleted) pageRelease.complete();
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      transport.beforePage = (_) => pageRelease.future;
      transport.deliverReceipt = (command, receipt) async {
        if (command.operation == OfflineOwnerOperation.pause) {
          validReceiptEntered.complete();
          await validReceiptRelease.future;
          return receipt;
        }
        return OfflineOwnerReceipt(
          commandId: receipt.commandId,
          identity: receipt.identity,
          revision: receipt.revision,
          catalogRevision: 6,
          value: receipt.value,
        );
      };
      final first = expectLater(
        facade.pause('1'),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      await validReceiptEntered.future;
      await expectLater(
        facade.cancel('1'),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      pageRelease.complete();
      validReceiptRelease.complete();
      await first;
      await Future<void>.delayed(Duration.zero);
      expect(facade.connectionState, OfflineConnectionState.unavailable);
      expect(identical(facade.entries, confirmed), isTrue);
      expect(source.pauseCalls, 1);
      expect(source.cancelCalls, 1);
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      expect(facade.entries.single.isPaused, isTrue);
      expect(source.pauseCalls, 1);
      expect(source.cancelCalls, 1);
    },
  );

  test('detach during catalog reload cannot publish its late result', () async {
    var catalog = 7;
    final entered = Completer<void>();
    final release = Completer<void>();
    final endpoint = OfflineOwnerEndpoint(
      downloads: _Downloads()..items = [_entry(1)],
      identity: () => _identity,
      catalogRevision: () async => catalog,
    );
    final facade = OfflineOwnerDownloads(
      endpoint.attach(),
      reloadCatalog: (minimum) async {
        if (minimum == 8) {
          entered.complete();
          await release.future;
        }
      },
    );
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      facade.dispose();
      await endpoint.close();
    });
    await facade.refresh();
    final confirmed = facade.entries;
    catalog = 8;
    final refreshing = expectLater(
      facade.refresh(),
      throwsA(isA<OfflineDownloadsUnavailableException>()),
    );
    await entered.future;
    await facade.detach();
    release.complete();
    await refreshing;
    expect(identical(facade.entries, confirmed), isTrue);
    expect(facade.catalogRevision, 7);
    expect(facade.connectionState, OfflineConnectionState.closed);
  });

  test(
    'a frozen multi-page snapshot never mixes live progress revisions',
    () async {
      final source = _Downloads()..items = List.generate(260, _entry);
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final connection = endpoint.attach();
      addTearDown(endpoint.close);
      final first = await connection.readPage();
      source.items = List.generate(
        260,
        (i) => _entry(i).copyWith(receivedBytes: 30),
      );
      source.changed();
      final second = await connection.readPage(
        snapshotId: first.snapshotId,
        offset: 128,
      );
      expect(second.revision, first.revision);
      expect(second.entries.every((entry) => entry.receivedBytes == 0), isTrue);
      await connection.releaseSnapshot(first.snapshotId);
      final fresh = await connection.readPage();
      expect(fresh.revision, greaterThan(first.revision));
      expect(fresh.entries.first.receivedBytes, 30);
    },
  );

  test(
    'page failure preserves a confirmed library and releases its pin',
    () async {
      final source = _Downloads()..items = List.generate(260, _entry);
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      var releases = 0;
      transport.afterRelease = () => releases++;
      transport.interceptPage = (page) {
        if (page.offset > 0) throw StateError('private URL must not escape');
        return page;
      };
      await expectLater(facade.refresh(), throwsStateError);
      expect(facade.connectionState, OfflineConnectionState.unavailable);
      expect(identical(facade.entries, confirmed), isTrue);
      expect(facade.errorMessage, isNot(contains('private URL')));
      expect(releases, 1);
      transport.interceptPage = null;
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      expect(facade.entries.length, 260);
    },
  );

  test(
    'mixed revision and duplicate IDs cannot publish a partial page',
    () async {
      final source = _Downloads()..items = List.generate(260, _entry);
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      transport.interceptPage = (page) => page.offset == 0
          ? page
          : _copyPage(page, revision: page.revision + 1);
      await expectLater(
        facade.refresh(),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      expect(identical(facade.entries, confirmed), isTrue);
      transport.interceptPage = (page) => page.offset == 0
          ? page
          : _copyPage(page, entries: [_entry(0), ...page.entries.skip(1)]);
      await expectLater(
        facade.refresh(),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      expect(identical(facade.entries, confirmed), isTrue);
    },
  );

  test('replaced boot and account generation reject stale snapshots', () async {
    final source = _Downloads()..items = [_entry(1)];
    var identity = _identity;
    final endpoint = OfflineOwnerEndpoint(
      downloads: source,
      identity: () => identity,
    );
    final transport = _Intercept(endpoint.attach());
    final facade = OfflineOwnerDownloads(transport);
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await endpoint.close();
    });
    await facade.refresh();
    final oldPage = await transport.inner.readPage();
    await transport.inner.releaseSnapshot(oldPage.snapshotId);
    identity = const OfflineOwnerIdentity(
      bootId: 'second-boot',
      authorizationGeneration: 5,
      accountId: 'bob',
    );
    await facade.refresh();
    transport.interceptPage = (_) => oldPage;
    await expectLater(
      facade.refresh(),
      throwsA(isA<OfflineOwnerProtocolException>()),
    );
    transport.interceptPage = null;
    await facade.refresh();
    identity = const OfflineOwnerIdentity(
      bootId: 'second-boot',
      authorizationGeneration: 4,
      accountId: 'alice',
    );
    await expectLater(
      facade.refresh(),
      throwsA(isA<OfflineOwnerProtocolException>()),
    );
  });

  test(
    'command future confirms a snapshot after durable operation ACK',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final facade = OfflineOwnerDownloads(endpoint.attach());
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      source.pauseBarrier = Completer<void>();
      var done = false;
      final pausing = facade.pause('1').then((_) => done = true);
      await _until(() => source.pauseCalls == 1);
      expect(done, isFalse);
      expect(facade.entries.single.isPaused, isFalse);
      source.pauseBarrier!.complete();
      await pausing;
      expect(facade.entries.single.isPaused, isTrue);
      expect(facade.connectionState, OfflineConnectionState.ready);
    },
  );

  test(
    'lost command reply is never replayed and refresh reveals its result',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach())..dropReceipt = true;
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      await expectLater(
        facade.pause('1'),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      await facade.refresh();
      expect(facade.entries.single.isPaused, isTrue);
      expect(source.pauseCalls, 1);
    },
  );

  test(
    'delayed commands retain the account authority at the user action',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      var identity = _identity;
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => identity,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      source.pauseBarrier = Completer<void>();
      final deliveringCancel = Completer<void>();
      transport.beforeCommand = (command) async {
        if (command.operation == OfflineOwnerOperation.cancel) {
          await deliveringCancel.future;
        }
      };
      final first = expectLater(
        facade.pause('1'),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      final second = expectLater(facade.cancel('1'), throwsA(anything));
      await _until(() => source.pauseCalls == 1);
      identity = const OfflineOwnerIdentity(
        bootId: 'first-boot',
        authorizationGeneration: 5,
        accountId: 'bob',
      );
      source.pauseBarrier!.complete();
      deliveringCancel.complete();
      await Future.wait([first, second]);
      expect(source.cancelCalls, 0);
    },
  );

  test(
    'cancel can reach owner while playback verification is pending',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      source.resolveBarrier = Completer<void>();
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final facade = OfflineOwnerDownloads(endpoint.attach());
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final resolving = facade.resolveLocalSource(_track(1));
      await _until(() => source.resolveCalls == 1);
      await facade.cancel('1');
      expect(source.cancelCalls, 1);
      source.resolveBarrier!.complete();
      expect(await resolving, isNull);
    },
  );

  test(
    'detach installs its shared Future before a reentrant notification',
    () async {
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads(),
        identity: () => _identity,
      );
      final facade = OfflineOwnerDownloads(endpoint.attach());
      addTearDown(() async {
        facade.dispose();
        await endpoint.close();
      });
      Future<void>? nested;
      facade.addListener(() {
        if (facade.connectionState == OfflineConnectionState.closed) {
          nested = facade.detach();
        }
      });
      final closing = facade.detach();
      expect(identical(closing, nested), isTrue);
      await closing;
    },
  );

  test(
    'invalidations permit a consumer to synchronously change the source',
    () async {
      final source = _Downloads();
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final connection = endpoint.attach();
      addTearDown(endpoint.close);
      var count = 0;
      final listening = connection.invalidations.listen((_) {
        count++;
        if (count == 1) source.changed();
      });
      source.changed();
      await _until(() => count == 2);
      await listening.cancel();
    },
  );

  test(
    'per-connection duplicate window shares execution and rejects ID reuse',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final connection = endpoint.attach();
      addTearDown(endpoint.close);
      source.pauseBarrier = Completer<void>();
      final command = OfflineOwnerCommand(
        commandId: 'one',
        identity: _identity,
        operation: OfflineOwnerOperation.pause,
        entryId: '1',
      );
      final first = connection.execute(command);
      final second = connection.execute(command);
      expect(identical(first, second), isTrue);
      expect(
        () => connection.execute(
          OfflineOwnerCommand(
            commandId: 'one',
            identity: _identity,
            operation: OfflineOwnerOperation.cancel,
            entryId: '1',
          ),
        ),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      source.pauseBarrier!.complete();
      await first;
      expect(source.pauseCalls, 1);
      expect(source.cancelCalls, 0);
    },
  );

  test(
    'malformed batch ACK and remote playback sources are rejected',
    () async {
      final source = _Downloads()..items = [_entry(1)];
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      transport.receiptValue = const OfflineEnqueueBatchResult(
        accepted: 100,
        skipped: 0,
        failed: 0,
      );
      await expectLater(
        facade.enqueueBatch([_track(1)]),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      await facade.refresh();
      transport.receiptValue = PlaybackSource(
        trackId: '115:1',
        uri: Uri.https('private.invalid', '/signed-audio'),
      );
      await expectLater(
        facade.resolveLocalSource(_track(1)),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
    },
  );

  test(
    'detach during pagination cannot publish after the facade closes',
    () async {
      final source = _Downloads()..items = List.generate(260, _entry);
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        facade.dispose();
        await endpoint.close();
      });
      final entered = Completer<void>();
      final release = Completer<void>();
      transport.beforePage = (offset) async {
        if (offset > 0) {
          entered.complete();
          await release.future;
        }
      };
      final reading = expectLater(facade.refresh(), throwsA(anything));
      await entered.future;
      await facade.detach();
      release.complete();
      await reading;
      expect(facade.entries, isEmpty);
      expect(facade.connectionState, OfflineConnectionState.closed);
      expect(source.cancelCalls, 0);
    },
  );

  test(
    'two facades share a real writer and UI detach does not cancel it',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tuneberth-owner-',
      );
      final bytes = List<int>.generate(128, (i) => i);
      final track = _track(9).copyWith(sha1: sha1.convert(bytes).toString());
      final body = StreamController<List<int>>();
      final listening = Completer<void>();
      body.onListen = () => listening.complete();
      var requests = 0;
      final manager = OfflineDownloadManager(
        directory: directory,
        accountId: () => 'alice',
        sessionEpoch: () => 4,
        resolveSource: (_, _) async => PlaybackSource(
          trackId: track.id,
          uri: Uri.https('owner.invalid', '/audio'),
        ),
        clientFactory: () => MockClient.streaming((_, _) async {
          requests++;
          return http.StreamedResponse(
            body.stream,
            200,
            contentLength: bytes.length,
          );
        }),
      );
      await manager.initialize();
      final endpoint = OfflineOwnerEndpoint(
        downloads: manager,
        identity: () => _identity,
      );
      final first = OfflineOwnerDownloads(endpoint.attach());
      final second = OfflineOwnerDownloads(endpoint.attach());
      addTearDown(() async {
        await first.detach();
        first.dispose();
        await second.detach();
        second.dispose();
        await endpoint.close();
        await manager.close();
        await directory.delete(recursive: true);
      });
      await Future.wait([first.refresh(), second.refresh()]);
      await first.enqueue(track);
      await listening.future;
      await first.detach();
      body.add(bytes);
      await body.close();
      await manager.waitForIdle();
      await second.refresh();
      expect(requests, 1);
      expect(second.entryFor(track)?.isComplete, isTrue);
      expect(await File(second.entryFor(track)!.filePath).readAsBytes(), bytes);
      expect(first.connectionState, OfflineConnectionState.closed);
    },
  );

  test(
    'unconfirmed pin release is retried before acquiring a new snapshot',
    () async {
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads(),
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach())..releaseFailures = 2;
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh(); // Confirmed data; its pin release failed.
      await expectLater(
        facade.refresh(),
        throwsStateError,
      ); // Cleanup still fails.
      await facade.refresh(); // The idempotent release now succeeds.
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
    },
  );

  test(
    'account invalidation updates identity without any download mutation',
    () async {
      var identity = _identity;
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads(),
        identity: () => identity,
      );
      final facade = OfflineOwnerDownloads(endpoint.attach());
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      final updated = Completer<void>();
      facade.addListener(() {
        if (!updated.isCompleted) updated.complete();
      });
      identity = const OfflineOwnerIdentity(
        bootId: 'first-boot',
        authorizationGeneration: 5,
        accountId: 'bob',
      );
      endpoint.authorityChanged();
      await updated.future;
      await facade.pause(
        'missing',
      ); // Old identity would be rejected by endpoint.
      expect(facade.connectionState, OfflineConnectionState.ready);
    },
  );

  test(
    'an initially unknown account can confirm within its durable generation',
    () async {
      var identity = const OfflineOwnerIdentity(
        bootId: 'scope-boot',
        authorizationGeneration: 7,
        accountId: null,
        accountScopeKnown: false,
      );
      final source = _Downloads();
      final endpoint = OfflineOwnerEndpoint(
        downloads: source,
        identity: () => identity,
      );
      final facade = OfflineOwnerDownloads(endpoint.attach());
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      identity = const OfflineOwnerIdentity(
        bootId: 'scope-boot',
        authorizationGeneration: 7,
        accountId: 'alice',
      );
      endpoint.authorityChanged();
      await facade.refresh();
      await facade.pause('missing');
      expect(source.pauseCalls, 1);
      expect(facade.connectionState, OfflineConnectionState.ready);
    },
  );

  for (final confirmed in <String?>['alice', null]) {
    test(
      'confirmed ${confirmed ?? 'signed out'} scope survives an unknown transition and rejects another account',
      () async {
        var identity = OfflineOwnerIdentity(
          bootId: 'scope-boot',
          authorizationGeneration: 7,
          accountId: confirmed,
        );
        final endpoint = OfflineOwnerEndpoint(
          downloads: _Downloads(),
          identity: () => identity,
        );
        final transport = _Intercept(endpoint.attach());
        final facade = OfflineOwnerDownloads(transport);
        addTearDown(() async {
          await facade.detach();
          facade.dispose();
          await endpoint.close();
        });
        await facade.refresh();
        identity = const OfflineOwnerIdentity(
          bootId: 'scope-boot',
          authorizationGeneration: 7,
          accountId: null,
          accountScopeKnown: false,
        );
        // Advance the authoritative revision without automatically reading the
        // deliberately invalid next scope; explicit refresh is the tested path.
        transport.forwardInvalidations = false;
        endpoint.authorityChanged();
        await facade.refresh();
        expect(facade.connectionState, OfflineConnectionState.ready);
        identity = const OfflineOwnerIdentity(
          bootId: 'scope-boot',
          authorizationGeneration: 7,
          accountId: 'bob',
        );
        endpoint.authorityChanged();
        await expectLater(
          facade.refresh(),
          throwsA(isA<OfflineOwnerProtocolException>()),
        );
        expect(facade.connectionState, OfflineConnectionState.unavailable);
        identity = const OfflineOwnerIdentity(
          bootId: 'scope-boot',
          authorizationGeneration: 8,
          accountId: 'bob',
        );
        endpoint.authorityChanged();
        await facade.refresh();
        expect(facade.connectionState, OfflineConnectionState.ready);
      },
    );
  }

  test(
    'a snapshot delayed beyond transport completion cannot restore ready',
    () async {
      final endpoint = OfflineOwnerEndpoint(
        downloads: _Downloads(),
        identity: () => _identity,
      );
      final transport = _Intercept(endpoint.attach());
      final facade = OfflineOwnerDownloads(transport);
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await endpoint.close();
      });
      final entered = Completer<void>();
      final release = Completer<void>();
      transport.afterPage = () async {
        entered.complete();
        await release.future;
      };
      final reading = expectLater(
        facade.refresh(),
        throwsA(isA<OfflineDownloadsUnavailableException>()),
      );
      await entered.future;
      await transport.inner.detach();
      await _until(
        () => facade.connectionState == OfflineConnectionState.unavailable,
      );
      release.complete();
      await reading;
      expect(facade.connectionState, OfflineConnectionState.unavailable);
      await expectLater(
        facade.refresh(),
        throwsA(isA<OfflineDownloadsUnavailableException>()),
      );
    },
  );
}

OfflineOwnerPage _copyPage(
  OfflineOwnerPage page, {
  int? revision,
  List<OfflineDownload>? entries,
  int? catalogRevision,
  bool clearCatalogRevision = false,
}) => OfflineOwnerPage(
  snapshotId: page.snapshotId,
  identity: page.identity,
  revision: revision ?? page.revision,
  catalogRevision: clearCatalogRevision
      ? null
      : (catalogRevision ?? page.catalogRevision),
  offset: page.offset,
  totalEntries: page.totalEntries,
  entries: entries ?? page.entries,
  storageQuotaBytes: page.storageQuotaBytes,
  storageCommittedBytes: page.storageCommittedBytes,
);

class _Intercept implements OfflineOwnerConnection {
  _Intercept(this.inner);
  final OfflineOwnerConnection inner;
  OfflineOwnerPage Function(OfflineOwnerPage)? interceptPage;
  Future<void> Function(int offset)? beforePage;
  Future<void> Function(OfflineOwnerCommand command)? beforeCommand;
  Future<void> Function()? afterPage;
  void Function()? afterRelease;
  bool dropReceipt = false;
  Object? receiptValue;
  OfflineOwnerReceipt Function(OfflineOwnerReceipt)? interceptReceipt;
  Future<OfflineOwnerReceipt> Function(
    OfflineOwnerCommand command,
    OfflineOwnerReceipt receipt,
  )?
  deliverReceipt;
  int releaseFailures = 0;
  bool forwardInvalidations = true;
  @override
  Stream<void> get invalidations =>
      forwardInvalidations ? inner.invalidations : const Stream.empty();
  @override
  Future<OfflineOwnerPage> readPage({
    String? snapshotId,
    int offset = 0,
  }) async {
    await beforePage?.call(offset);
    final page = await inner.readPage(snapshotId: snapshotId, offset: offset);
    await afterPage?.call();
    return interceptPage?.call(page) ?? page;
  }

  @override
  Future<void> releaseSnapshot(String snapshotId) async {
    if (releaseFailures > 0) {
      releaseFailures--;
      throw StateError('release unconfirmed');
    }
    await inner.releaseSnapshot(snapshotId);
    afterRelease?.call();
  }

  @override
  Future<OfflineOwnerReceipt> execute(OfflineOwnerCommand command) async {
    await beforeCommand?.call(command);
    final receipt = await inner.execute(command);
    if (dropReceipt) throw StateError('reply dropped');
    final result = OfflineOwnerReceipt(
      commandId: receipt.commandId,
      identity: receipt.identity,
      revision: receipt.revision,
      catalogRevision: receipt.catalogRevision,
      value: receiptValue ?? receipt.value,
    );
    final delivered = deliverReceipt == null
        ? result
        : await deliverReceipt!(command, result);
    return interceptReceipt?.call(delivered) ?? delivered;
  }

  @override
  Future<void> detach() => inner.detach();
}

class _Downloads extends ChangeNotifier implements OfflineDownloads {
  List<OfflineDownload> items = [];
  Completer<void>? pauseBarrier;
  Completer<void>? resolveBarrier;
  int resolveCalls = 0;
  int pauseCalls = 0;
  int cancelCalls = 0;
  void changed() => notifyListeners();
  @override
  OfflineConnectionState get connectionState => OfflineConnectionState.ready;
  @override
  String? get errorMessage => null;
  @override
  List<OfflineDownload> get entries => List.unmodifiable(items);
  @override
  int? get storageQuotaBytes => null;
  @override
  int get storageCommittedBytes => 0;
  @override
  OfflineDownload? entryFor(MusicTrack track) => null;
  @override
  Future<void> pause(String id) async {
    pauseCalls++;
    await pauseBarrier?.future;
    items = [
      for (final item in items)
        if (item.id == id)
          item.copyWith(status: OfflineDownloadStatus.paused)
        else
          item,
    ];
    // Deliberately no notification: the ACK must still advance the snapshot.
  }

  @override
  Future<void> cancel(String id) async {
    cancelCalls++;
  }

  @override
  Future<void> enqueue(MusicTrack track) async {}
  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async =>
      OfflineEnqueueBatchResult(accepted: tracks.length, skipped: 0, failed: 0);
  @override
  Future<void> remove(String id) async {}
  @override
  Future<void> resume(String id) async {}
  @override
  Future<void> retry(String id) async {}
  @override
  Future<void> setStorageQuotaBytes(int? value) async {}
  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) async {
    resolveCalls++;
    await resolveBarrier?.future;
    return null;
  }
}
