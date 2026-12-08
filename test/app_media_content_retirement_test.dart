import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/data/media_relink_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';

const _track = MusicTrack(
  id: 'local:fixture',
  sourceId: '/fixture.flac',
  sourceType: MusicSourceType.local,
  filePath: '/fixture.flac',
  title: 'Fixture',
);
final _fingerprint = MediaContentFingerprint(
  sha1: List.filled(40, 'a').join(),
  byteSize: 123,
);

final class _Verifier implements MediaContentVerifier {
  final entered = Completer<void>();
  final release = Completer<void>();
  final closing = Completer<void>();
  bool Function()? cancellation;
  var calls = 0;

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    calls++;
    cancellation = isCancelled;
    entered.complete();
    await release.future;
    return VerifiedMediaContent(
      trackId: selectedTarget.id,
      fingerprint: expected,
      sourceScope: {'kind': 'fixture'},
      recheck: (_) async {},
    );
  }

  @override
  Future<void> close() async {
    if (!closing.isCompleted) closing.complete();
    await release.future;
  }
}

/// Deliberately does not drain its recheck in close: the graph dispatcher must
/// track its own accepted continuations before shared resources can be freed.
final class _RecheckVerifier implements MediaContentVerifier {
  final entered = Completer<void>();
  final release = Completer<void>();
  final closing = Completer<void>();
  bool Function()? cancellation;

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async => VerifiedMediaContent(
    trackId: selectedTarget.id,
    fingerprint: expected,
    sourceScope: {'kind': 'fixture'},
    recheck: (cancelled) async {
      cancellation = cancelled;
      entered.complete();
      await release.future;
    },
  );

  @override
  Future<void> close() async {
    if (!closing.isCompleted) closing.complete();
  }
}

final class _Engine extends NoopPlaybackEngine {
  var disposals = 0;

  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }
}

final class _Documents extends AndroidSafLibrary {
  var disposals = 0;

  @override
  Future<void> dispose() async => disposals++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final restore in [false, true]) {
    test(
      '${restore ? 'restore retirement' : 'ordinary shutdown'} drains verification before shared readers and native audio',
      () async {
        final source = _Verifier();
        final verifier = MediaRelinkContentVerifier(local: source);
        final engine = _Engine();
        final documents = _Documents();
        final deps = AppDependencies.createInMemory(
          mediaContentVerifier: verifier,
          playbackEngine: engine,
          safLibrary: documents,
        );
        addTearDown(() async {
          if (!source.release.isCompleted) source.release.complete();
          await deps.dispose();
        });
        final observation = expectLater(
          deps.mediaContentVerifier.verifyTarget(
            _track,
            expected: _fingerprint,
          ),
          throwsA(
            isA<MediaContentVerificationException>().having(
              (error) => error.failure,
              'retired result',
              MediaContentVerificationFailure.cancelled,
            ),
          ),
        );
        await source.entered.future;
        var finished = false;
        final closing = (restore ? deps.retireForRestore() : deps.dispose())
            .then((_) {
              finished = true;
            });
        expect(source.cancellation!(), isTrue);
        await source.closing.future;
        await Future<void>.delayed(Duration.zero);
        expect(finished, isFalse);
        expect(engine.disposals, 0);
        expect(documents.disposals, 0);
        await expectLater(
          deps.mediaContentVerifier.verifyTarget(
            _track,
            expected: _fingerprint,
          ),
          throwsA(isA<MediaContentVerificationException>()),
        );
        expect(source.calls, 1);
        source.release.complete();
        await observation;
        await closing;
        expect(engine.disposals, 1);
        expect(documents.disposals, 1);
        expect(deps.hasReleasedGraphResources, isTrue);
      },
    );

    test(
      '${restore ? 'restore retirement' : 'ordinary shutdown'} drains an accepted proof recheck before releasing shared resources',
      () async {
        final source = _RecheckVerifier();
        final engine = _Engine();
        final documents = _Documents();
        final deps = AppDependencies.createInMemory(
          mediaContentVerifier: MediaRelinkContentVerifier(local: source),
          playbackEngine: engine,
          safLibrary: documents,
        );
        addTearDown(() async {
          if (!source.release.isCompleted) source.release.complete();
          await deps.dispose();
        });
        final proof = await deps.mediaContentVerifier.verifyTarget(
          _track,
          expected: _fingerprint,
        );
        final checking = expectLater(
          proof.ensureCurrent(),
          throwsA(
            isA<MediaContentVerificationException>().having(
              (error) => error.failure,
              'retired recheck',
              MediaContentVerificationFailure.cancelled,
            ),
          ),
        );
        await source.entered.future;
        var finished = false;
        final closing = (restore ? deps.retireForRestore() : deps.dispose())
            .then((_) => finished = true);
        await source.closing.future;
        await Future<void>.delayed(Duration.zero);
        expect(source.cancellation!(), isTrue);
        expect(finished, isFalse);
        expect(engine.disposals, 0);
        expect(documents.disposals, 0);
        source.release.complete();
        await checking;
        await closing;
        expect(engine.disposals, 1);
        expect(documents.disposals, 1);
      },
    );
  }
}
