import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/data/local_media_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

MediaContentFingerprint _fingerprint(List<int> bytes) =>
    MediaContentFingerprint(
      sha1: sha1.convert(bytes).toString(),
      byteSize: bytes.length,
    );

TypeMatcher<MediaContentVerificationException> _failure(
  MediaContentVerificationFailure failure,
) => isA<MediaContentVerificationException>().having(
  (error) => error.failure,
  'failure',
  failure,
);

/// Observes real file reads, retaining the operating system's file/stat APIs.
/// Hooks reproduce changes between observations without replacing the verifier.
final class _ObservedIO extends IOOverrides {
  _ObservedIO(this.selectedPath);

  final String selectedPath;
  final List<String> createdFiles = [];
  final List<List<int>> buffers = [];
  final List<int> requestedBytes = [];
  FutureOr<void> Function()? beforeRead;
  FutureOr<void> Function(int count)? afterRead;
  FutureOr<void> Function(int attempt)? beforeClose;
  FutureOr<void> Function()? afterClose;
  FileStat Function(FileStat actual, int call)? statView;
  String Function(String actual, int call)? canonicalView;
  int openCount = 0;
  int closeCount = 0;
  int closeAttempts = 0;
  final readers = <_ObservedReader>[];
  final closingReaders = <_ObservedReader>[];
  int readCount = 0;
  int bytesRead = 0;
  int statCount = 0;
  int canonicalCount = 0;

  @override
  File createFile(String path) {
    createdFiles.add(path);
    final file = super.createFile(path);
    return path == selectedPath ? _ObservedFile(file, this) : file;
  }
}

final class _ObservedFile implements File {
  _ObservedFile(this.file, this.io);

  final File file;
  final _ObservedIO io;

  @override
  String get path => file.path;

  @override
  Future<String> resolveSymbolicLinks() async {
    final canonical = await file.resolveSymbolicLinks();
    io.canonicalCount++;
    return io.canonicalView?.call(canonical, io.canonicalCount) ?? canonical;
  }

  @override
  Future<FileStat> stat() async {
    final actual = await file.stat();
    io.statCount++;
    return io.statView?.call(actual, io.statCount) ?? actual;
  }

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final reader = await file.open(mode: mode);
    io.openCount++;
    final observed = _ObservedReader(reader, io);
    io.readers.add(observed);
    return observed;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ObservedReader implements RandomAccessFile {
  _ObservedReader(this.reader, this.io);

  final RandomAccessFile reader;
  final _ObservedIO io;
  bool isOpen = true;

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    io.readCount++;
    io.buffers.add(buffer);
    io.requestedBytes.add((end ?? buffer.length) - start);
    await io.beforeRead?.call();
    final count = await reader.readInto(buffer, start, end);
    io.bytesRead += count;
    await io.afterRead?.call(count);
    return count;
  }

  @override
  Future<void> close() async {
    io.closeAttempts++;
    io.closingReaders.add(this);
    await io.beforeClose?.call(io.closeAttempts);
    await reader.close();
    isOpen = false;
    io.closeCount++;
    await io.afterClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _StatView implements FileStat {
  _StatView(this.actual, {this.sizeOverride, this.modifiedOverride});

  final FileStat actual;
  final int? sizeOverride;
  final DateTime? modifiedOverride;

  @override
  DateTime get accessed => actual.accessed;
  @override
  DateTime get changed => actual.changed;
  @override
  DateTime get modified => modifiedOverride ?? actual.modified;
  @override
  int get mode => actual.mode;
  @override
  int get size => sizeOverride ?? actual.size;
  @override
  FileSystemEntityType get type => actual.type;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late File file;
  late LocalMediaContentVerifier verifier;
  final bytes = List<int>.generate(150123, (index) => (index * 17) % 251);

  setUp(() async {
    final temporary = await Directory.systemTemp.createTemp('local-content-');
    directory = Directory(await temporary.resolveSymbolicLinks());
    file = await File(p.join(directory.path, 'chosen.flac'))
        .writeAsBytes(bytes);
    verifier = LocalMediaContentVerifier();
  });

  tearDown(() async {
    await verifier.close();
    await directory.delete(recursive: true);
  });

  MusicTrack target() => MusicTrack(
    id: 'local:chosen',
    sourceId: directory.path,
    sourceType: MusicSourceType.local,
    title: 'Chosen song',
    filePath: file.path,
    fileSize: bytes.length,
    sha1: sha1.convert(bytes).toString(),
  );

  test(
    'reads only the selected complete file with one reusable fixed buffer',
    () async {
      await File(p.join(directory.path, 'unselected.flac'))
          .writeAsBytes([1, 2]);
      final io = _ObservedIO(file.path);
      await IOOverrides.runWithIOOverrides(() async {
        final proof = await verifier.verifyTarget(
          target().copyWith(fileSize: 1, sha1: 'f' * 40),
          expected: _fingerprint(bytes),
        );

        expect(proof.trackId, 'local:chosen');
        expect(proof.fingerprint, _fingerprint(bytes));
        expect(proof.sourceScope['kind'], 'local');
        expect(proof.sourceScope['byteSize'], bytes.length.toString());
        expect(() => proof.sourceScope.clear(), throwsUnsupportedError);
        expect(io.createdFiles.toSet(), {file.path});
        expect(io.bytesRead, bytes.length);
        expect(io.readCount, greaterThan(2));
        expect(io.buffers.toSet(), hasLength(1));
        expect(
          io.buffers.every((buffer) => buffer.length == 64 * 1024),
          isTrue,
        );
        expect(io.requestedBytes.last, 1);
        expect(io.openCount, 1);
        expect(io.closeCount, 1);

        await proof.ensureCurrent();
        expect(io.bytesRead, bytes.length * 2);
        expect(io.openCount, 2);
        expect(io.closeCount, 2);
        await proof.close();
      }, io);
    },
  );

  for (final length in [100, 150122, 150124, 300000]) {
    test(
      'counts actual bytes and bounds a $length-byte body at expected plus one',
      () async {
        await file.writeAsBytes(
          List<int>.generate(length, (index) => index % 251),
        );
        final io = _ObservedIO(file.path);

        await IOOverrides.runWithIOOverrides(() async {
          await expectLater(
            verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
            throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
          );
        }, io);

        expect(io.bytesRead, length < bytes.length ? length : bytes.length + 1);
        expect(io.requestedBytes.every((count) => count <= 64 * 1024), isTrue);
        expect(io.openCount, 1);
        expect(io.closeCount, 1);
      },
    );
  }

  test('same size and mtime never allow a cached digest to authorize changed bytes', () async {
    final oldStat = await file.stat();
    final changed = List<int>.of(bytes);
    changed[bytes.length - 1] ^= 1;
    await file.writeAsBytes(changed);
    await file.setLastModified(oldStat.modified);
    final io = _ObservedIO(file.path)..statView = (_, _) => oldStat;

    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
        throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
      );
    }, io);

    expect(io.bytesRead, bytes.length);
    expect(io.closeCount, 1);
  });

  test(
    'ensureCurrent rehashes even when every observed stat field stays equal',
    () async {
      final stat = await file.stat();
      final io = _ObservedIO(file.path)..statView = (_, _) => stat;
      await IOOverrides.runWithIOOverrides(() async {
        final proof = await verifier.verifyTarget(
          target(),
          expected: _fingerprint(bytes),
        );
        final changed = List<int>.of(bytes);
        changed[bytes.length - 1] ^= 1;
        await file.writeAsBytes(changed);
        await file.setLastModified(stat.modified);

        await expectLater(
          proof.ensureCurrent(),
          throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
        );
        expect(io.bytesRead, bytes.length * 2);
        expect(io.openCount, 2);
        expect(io.closeCount, 2);
        await proof.close();
      }, io);
    },
  );

  test(
    'a changed stat is rejected even when a fresh full hash still matches',
    () async {
      final io = _ObservedIO(file.path);
      await IOOverrides.runWithIOOverrides(() async {
        final proof = await verifier.verifyTarget(
          target(),
          expected: _fingerprint(bytes),
        );
        io.statView = (stat, _) => _StatView(
          stat,
          modifiedOverride: stat.modified.add(const Duration(seconds: 1)),
        );

        await expectLater(
          proof.ensureCurrent(),
          throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
        );
        expect(io.bytesRead, bytes.length * 2);
        expect(io.closeCount, 2);
      }, io);
    },
  );

  test(
    'before and after stat changes revoke an otherwise matching read',
    () async {
      final io = _ObservedIO(file.path)
        ..statView = (stat, call) =>
            call == 1 ? stat : _StatView(stat, sizeOverride: stat.size + 1);
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
        );
      }, io);
      expect(io.bytesRead, bytes.length);
      expect(io.closeCount, 1);
    },
  );

  test('a stable stat size must still agree with counted bytes', () async {
    final io = _ObservedIO(file.path)
      ..statView = (stat, _) => _StatView(stat, sizeOverride: stat.size + 1);
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
        throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
      );
    }, io);
    expect(io.bytesRead, bytes.length);
    expect(io.closeCount, 1);
  });

  test(
    'canonical path changes after reading are rejected and readers close',
    () async {
      final io = _ObservedIO(file.path)
        ..canonicalView = (actual, call) =>
            call == 1 ? actual : p.join(directory.path, 'replacement.flac');
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
        );
      }, io);
      expect(io.closeCount, 1);
    },
  );

  test('canonical aliases are rejected before opening content', () async {
    final io = _ObservedIO(file.path)
      ..canonicalView = (_, _) => p.join(directory.path, 'linked-target.flac');
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
        throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
      );
    }, io);
    expect(io.openCount, 0);
  });

  test('file type is rechecked after closing the reader', () async {
    final io = _ObservedIO(file.path)
      ..afterClose = () async {
        await file.delete();
        await Directory(file.path).create();
      };
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
        throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
      );
    }, io);
    expect(io.closeCount, 1);
  });

  for (final type in MusicSourceType.values.where(
    (type) => type != MusicSourceType.local,
  )) {
    test('rejects nonlocal source ${type.name} before opening files', () async {
      final io = _ObservedIO(file.path);
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(
            target().copyWith(sourceType: type),
            expected: _fingerprint(bytes),
          ),
          throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
        );
      }, io);
      expect(io.createdFiles, isEmpty);
      expect(io.openCount, 0);
    });
  }

  for (final invalid in [
    (
      name: 'temporary',
      change: (MusicTrack track) => track.copyWith(isTemporary: true),
    ),
    (
      name: 'content URI',
      change: (MusicTrack track) =>
          track.copyWith(filePath: 'content://provider/document/music'),
    ),
    (
      name: 'file URI',
      change: (MusicTrack track) =>
          track.copyWith(filePath: 'file:///private/song.flac'),
    ),
    (
      name: 'relative path',
      change: (MusicTrack track) => track.copyWith(filePath: 'song.flac'),
    ),
    (
      name: 'empty path',
      change: (MusicTrack track) => track.copyWith(filePath: ''),
    ),
    (name: 'empty ID', change: (MusicTrack track) => track.copyWith(id: '')),
    (
      name: 'restored provenance',
      change: (MusicTrack track) => track.copyWith(
        restoredFrom: const RestoredTrackOrigin(
          libraryId: '0123456789abcdef0123456789abcdef',
          trackId: 'local:old',
          sourceType: MusicSourceType.local,
        ),
      ),
    ),
  ]) {
    test('rejects ${invalid.name} targets before file operations', () async {
      final io = _ObservedIO(file.path);
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(
            invalid.change(target()),
            expected: _fingerprint(bytes),
          ),
          throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
        );
      }, io);
      expect(io.createdFiles, isEmpty);
    });
  }

  test('missing files and directories never produce a proof', () async {
    await expectLater(
      verifier.verifyTarget(
        target().copyWith(filePath: directory.path),
        expected: _fingerprint(bytes),
      ),
      throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
    );
    await file.delete();
    await expectLater(
      verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
      throwsA(_failure(MediaContentVerificationFailure.unavailable)),
    );
  });

  test('cancellation before reading opens nothing', () async {
    final io = _ObservedIO(file.path);
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(
          target(),
          expected: _fingerprint(bytes),
          isCancelled: () => true,
        ),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
    }, io);
    expect(io.createdFiles, isEmpty);
  });

  test(
    'a cancellation callback cannot reopen admission while closing',
    () async {
      final io = _ObservedIO(file.path);
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(
            target(),
            expected: _fingerprint(bytes),
            isCancelled: () {
              unawaited(verifier.close());
              return false;
            },
          ),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
      }, io);
      expect(io.createdFiles, isEmpty);
    },
  );

  test('cancellation during a bounded read closes its reader', () async {
    var cancelled = false;
    final io = _ObservedIO(file.path)
      ..afterRead = (_) {
        cancelled = true;
      };
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(
          target(),
          expected: _fingerprint(bytes),
          isCancelled: () => cancelled,
        ),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
    }, io);
    expect(io.readCount, 1);
    expect(io.closeCount, 1);
  });

  test('read failures are sanitized and still close the reader', () async {
    final io = _ObservedIO(file.path)
      ..beforeRead = () => throw StateError('/private/secret.flac');
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
        throwsA(
          _failure(MediaContentVerificationFailure.unavailable).having(
            (error) => error.toString(),
            'safe message',
            isNot(contains('/private/secret.flac')),
          ),
        ),
      );
    }, io);
    expect(io.closeCount, 1);
  });

  test(
    'reader close failures cannot publish a proof or expose raw errors',
    () async {
      final io = _ObservedIO(file.path)
        ..beforeClose = (attempt) {
          if (attempt == 1) throw StateError('/private/secret.flac');
        };
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(
            _failure(MediaContentVerificationFailure.unavailable).having(
              (error) => error.toString(),
              'safe message',
              isNot(contains('/private/secret.flac')),
            ),
          ),
        );
      }, io);
      expect(io.closeCount, 0);
      expect(io.closeAttempts, 1);
      expect(io.readers.single.isOpen, isTrue);
      await verifier.close();
      expect(io.openCount, 1);
      expect(io.closeAttempts, 2);
      expect(io.closeCount, 1);
      expect(io.readers.single.isOpen, isFalse);
      expect(io.closingReaders, [io.readers.single, io.readers.single]);
    },
  );

  test(
    'failed shutdown retains its exact reader for repeated safe close retries',
    () async {
      final io = _ObservedIO(file.path)
        ..beforeClose = (attempt) {
          if (attempt <= 3) {
            throw FileSystemException('close failed', '/private/secret.flac');
          }
        };
      await IOOverrides.runWithIOOverrides(() async {
        await expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(_failure(MediaContentVerificationFailure.unavailable)),
        );
      }, io);
      final exactReader = io.readers.single;
      for (var attempt = 2; attempt <= 3; attempt++) {
        final closing = verifier.close();
        expect(verifier.close(), same(closing));
        await expectLater(
          closing,
          throwsA(
            _failure(MediaContentVerificationFailure.unavailable).having(
              (error) => error.toString(),
              'safe close failure',
              isNot(contains('/private/secret.flac')),
            ),
          ),
        );
        expect(io.closeAttempts, attempt);
        expect(exactReader.isOpen, isTrue);
        await expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
      }
      await verifier.close();
      await verifier.close();
      expect(io.closeAttempts, 4);
      expect(io.closeCount, 1);
      expect(io.openCount, 1);
      expect(exactReader.isOpen, isFalse);
      expect(io.closingReaders, List.filled(4, exactReader));
    },
  );

  test('shutdown attempts every unconfirmed reader and retries only the remaining exact handle', () async {
    final io = _ObservedIO(file.path)
      ..beforeClose = (attempt) {
        if (attempt <= 3) throw StateError('/private/secret.flac');
      };
    await IOOverrides.runWithIOOverrides(() async {
      for (var observation = 0; observation < 2; observation++) {
        await expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(_failure(MediaContentVerificationFailure.unavailable)),
        );
      }
    }, io);
    expect(io.readers, hasLength(2));
    final first = io.readers[0];
    final second = io.readers[1];
    await expectLater(
      verifier.close(),
      throwsA(_failure(MediaContentVerificationFailure.unavailable)),
    );
    expect(first.isOpen, isTrue);
    expect(second.isOpen, isFalse);
    expect(io.closeAttempts, 4);
    await verifier.close();
    expect(first.isOpen, isFalse);
    expect(io.closeCount, 2);
    expect(io.openCount, 2);
    expect(io.closingReaders, [first, second, first, second, first]);
  });

  test(
    'shutdown drains active reads before retrying a failed finally close',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final io = _ObservedIO(file.path)
        ..beforeRead = () async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }
        ..beforeClose = (attempt) {
          if (attempt == 1) throw StateError('/private/secret.flac');
        };
      await IOOverrides.runWithIOOverrides(() async {
        final rejected = expectLater(
          verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          var drained = false;
          final closing = verifier.close().then((_) => drained = true);
          await Future<void>.delayed(Duration.zero);
          expect(drained, isFalse);
          release.complete();
          await rejected;
          await closing;
          expect(drained, isTrue);
          expect(io.openCount, 1);
          expect(io.closeAttempts, 2);
          expect(io.closeCount, 1);
          expect(io.readers.single.isOpen, isFalse);
        } finally {
          if (!release.isCompleted) release.complete();
        }
      }, io);
    },
  );

  test(
    'close revokes immediately and drains an already opened reader',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final io = _ObservedIO(file.path)
        ..beforeRead = () async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        };
      await IOOverrides.runWithIOOverrides(() async {
        final reading = verifier.verifyTarget(
          target(),
          expected: _fingerprint(bytes),
        );
        final rejected = expectLater(
          reading,
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          var drained = false;
          final closing = verifier.close().then((_) => drained = true);
          await Future<void>.delayed(Duration.zero);
          expect(drained, isFalse);
          release.complete();
          await rejected;
          await closing;
          expect(drained, isTrue);
          expect(io.closeCount, 1);
        } finally {
          if (!release.isCompleted) release.complete();
        }
      }, io);
    },
  );

  test(
    'proof close revokes an in-flight full recheck without retaining a reader',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final io = _ObservedIO(file.path);
      await IOOverrides.runWithIOOverrides(() async {
        final proof = await verifier.verifyTarget(
          target(),
          expected: _fingerprint(bytes),
        );
        io.beforeRead = () async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        };
        final rejected = expectLater(
          proof.ensureCurrent(),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          await proof.close();
          release.complete();
          await rejected;
          expect(io.closeCount, 2);
        } finally {
          if (!release.isCompleted) release.complete();
        }
      }, io);
    },
  );

  test('closing a verifier revokes its proofs and rejects new work', () async {
    final io = _ObservedIO(file.path);
    await IOOverrides.runWithIOOverrides(() async {
      final proof = await verifier.verifyTarget(
        target(),
        expected: _fingerprint(bytes),
      );
      await verifier.close();
      await expectLater(
        proof.ensureCurrent(),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      await expectLater(
        verifier.verifyTarget(target(), expected: _fingerprint(bytes)),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      expect(io.openCount, 1);
      expect(io.closeCount, 1);
    }, io);
  });
}
