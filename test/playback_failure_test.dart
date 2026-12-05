import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/playback/data/playback_failure_mapper.dart';
import 'package:tuneberth/features/playback/domain/playback_failure.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

class _HostileError {
  @override
  String toString() => throw StateError('must not stringify arbitrary payload');
}

void main() {
  group('typed 115 failures', () {
    test(
      'revoked playback session requires account action without URL refresh',
      () {
        final failure = classifyPlaybackFailure(
          '账号状态已改变，请重新选择曲目',
          isCloud: true,
        );
        expect(failure.kind, PlaybackFailureKind.authentication);
        expect(failure.requiresSettings, isTrue);
        expect(failure.refreshCloudSource, isFalse);
      },
    );
    for (final code in [99, 40100000, 401, 401999]) {
      test('authorization code $code requires account action', () {
        final failure = classifyPlaybackFailure(
          Open115Exception(
            kind: Open115ErrorKind.apiError,
            message: 'token=secret',
            code: code,
          ),
          isCloud: true,
        );
        expect(failure.kind, PlaybackFailureKind.authentication);
        expect(failure.requiresSettings, isTrue);
        expect(failure.actionLabel, '重新授权');
        expect(failure.canRetry, isFalse);
        expect(failure.refreshCloudSource, isFalse);
      });
    }

    for (final entry in <Open115ErrorKind, PlaybackFailureKind>{
      Open115ErrorKind.authExpired: PlaybackFailureKind.authentication,
      Open115ErrorKind.permissionDenied: PlaybackFailureKind.permission,
      Open115ErrorKind.notFound: PlaybackFailureKind.notFound,
      Open115ErrorKind.cancelled: PlaybackFailureKind.cancelled,
      Open115ErrorKind.network: PlaybackFailureKind.network,
      Open115ErrorKind.rateLimited: PlaybackFailureKind.network,
      Open115ErrorKind.apiError: PlaybackFailureKind.unknown,
    }.entries) {
      test('${entry.key} is classified without refreshing an API error', () {
        final failure = classifyPlaybackFailure(
          Open115Exception(kind: entry.key, message: 'private server message'),
          isCloud: true,
        );
        expect(failure.kind, entry.value);
        expect(failure.refreshCloudSource, isFalse);
      });
    }

    for (final entry in <int, PlaybackFailureKind>{
      401: PlaybackFailureKind.authentication,
      403: PlaybackFailureKind.permission,
      404: PlaybackFailureKind.notFound,
      503: PlaybackFailureKind.network,
    }.entries) {
      test('API HTTP ${entry.key} preserves account/file semantics', () {
        final failure = classifyPlaybackFailure(
          Open115Exception(
            kind: Open115ErrorKind.apiError,
            message: 'private',
            httpStatus: entry.key,
          ),
          isCloud: true,
        );
        expect(failure.kind, entry.value);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
  });

  group('SAF and filesystem failures', () {
    for (final code in ['GRANT_DENIED', 'SOURCE_UNAVAILABLE']) {
      test('$code requires directory authorization', () {
        final failure = classifyPlaybackFailure(
          AndroidSafException(code, 'content://secret/provider'),
          isContentUri: true,
        );
        expect(failure.kind, PlaybackFailureKind.permission);
        expect(failure.requiresSettings, isTrue);
        expect(failure.actionLabel, '检查授权');
        expect(failure.message, contains('重新授权'));
        expect(failure.refreshCloudSource, isFalse);
      });
    }
    for (final code in ['SCAN_CANCELLED', 'READ_CANCELLED']) {
      test('$code is not retryable', () {
        final failure = classifyPlaybackFailure(
          AndroidSafException(code, 'private'),
        );
        expect(failure.kind, PlaybackFailureKind.cancelled);
        expect(failure.canRetry, isFalse);
        expect(failure.actionLabel, isNull);
      });
    }
    test('missing SAF document does not request cloud link refresh', () {
      final failure = classifyPlaybackFailure(
        const AndroidSafException('DOCUMENT_NOT_FOUND', 'private'),
        isContentUri: true,
      );
      expect(failure.kind, PlaybackFailureKind.notFound);
      expect(failure.message, contains('文档'));
      expect(failure.refreshCloudSource, isFalse);
    });
    test('unknown SAF error keeps provider diagnostics private', () {
      final failure = classifyPlaybackFailure(
        const AndroidSafException('INVALID_RESPONSE', 'Bearer secret'),
      );
      expect(failure.kind, PlaybackFailureKind.unknown);
      expect(failure.message, isNot(contains('secret')));
    });
    for (final code in [2, 3]) {
      test('missing OS file code $code offers a rescan', () {
        final failure = classifyPlaybackFailure(
          FileSystemException(
            'private',
            r'C:\private\song.mp3',
            OSError('', code),
          ),
        );
        expect(failure.kind, PlaybackFailureKind.notFound);
        expect(failure.canRetry, isFalse);
        expect(failure.message, contains('重新扫描'));
      });
    }
    for (final code in [5, 13]) {
      test('permission OS file code $code offers settings', () {
        final failure = classifyPlaybackFailure(
          FileSystemException(
            'private',
            '/private/song.flac',
            OSError('', code),
          ),
        );
        expect(failure.kind, PlaybackFailureKind.permission);
        expect(failure.requiresSettings, isTrue);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
    test('offline missing file directs the user to download again', () {
      final failure = classifyPlaybackFailure(
        StateError('离线文件不存在或校验失败，请重新下载'),
        isOffline: true,
      );
      expect(failure.kind, PlaybackFailureKind.notFound);
      expect(failure.message, contains('重新下载'));
      expect(failure.refreshCloudSource, isFalse);
    });
    test('source check missing path is not exposed', () {
      final failure = classifyPlaybackFailure(
        StateError(r'本地音频文件不存在或无法访问：C:\private\song.mp3'),
      );
      expect(failure.kind, PlaybackFailureKind.notFound);
      expect(failure.message, isNot(contains('private')));
    });
  });

  group('transport and native media failures', () {
    for (final error in <Object>[
      TimeoutException('https://private.test/?token=secret'),
      const SocketException('host-secret'),
      const HttpException('Connection closed', uri: null),
      http.ClientException('Authorization: Bearer secret'),
      const HandshakeException('private certificate'),
    ]) {
      test('${error.runtimeType} is retryable and safe', () {
        final failure = classifyPlaybackFailure(error, isCloud: true);
        expect(failure.kind, PlaybackFailureKind.network);
        expect(failure.canRetry, isTrue);
        expect(failure.refreshCloudSource, isTrue);
        expect(failure.message, isNot(contains('secret')));
        expect(classifyPlaybackFailure(error).refreshCloudSource, isFalse);
      });
    }
    for (final message in [
      'HTTP error 401 Unauthorized',
      'HTTP/1.1 403 Forbidden',
      'Server returned 403 Forbidden',
      '403 Forbidden',
      'HTTP status code: 401',
      'Signature has expired',
      'signature expired',
      'signature-expired',
      'URL has expired',
      '播放链接已过期',
      'Connection reset by peer',
      'Network is unreachable',
      'Failed to resolve hostname',
      'HTTP error 503 Service Unavailable',
      'Server returned 503 Service Unavailable',
    ]) {
      test('native "$message" can refresh only cloud media', () {
        final failure = classifyPlaybackFailure(message, isCloud: true);
        expect(failure.kind, PlaybackFailureKind.network);
        expect(failure.canRetry, isTrue);
        expect(failure.refreshCloudSource, isTrue);
        expect(classifyPlaybackFailure(message).refreshCloudSource, isFalse);
        expect(
          classifyPlaybackFailure(
            message,
            isCloud: true,
            isOffline: true,
          ).refreshCloudSource,
          isFalse,
        );
        expect(
          classifyPlaybackFailure(
            message,
            isCloud: true,
            isContentUri: true,
          ).refreshCloudSource,
          isFalse,
        );
      });
    }
    for (final message in [
      'No such file or directory',
      'File not found',
      'HTTP error 404 Not Found',
    ]) {
      test('native missing source "$message" does not refresh blindly', () {
        final failure = classifyPlaybackFailure(message, isCloud: true);
        expect(failure.kind, PlaybackFailureKind.notFound);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
    for (final message in [
      'Permission denied',
      'Access is denied',
      'java.lang.SecurityException: private provider',
    ]) {
      test('native permission "$message" requires authorization', () {
        final failure = classifyPlaybackFailure(message, isContentUri: true);
        expect(failure.kind, PlaybackFailureKind.permission);
        expect(failure.requiresSettings, isTrue);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
    for (final message in [
      'Unsupported codec mp3',
      'Failed to initialize decoder',
      'Failed to recognize file format',
      "Audio codec 'example' is not supported",
      'Invalid data found when processing input',
    ]) {
      test('decoder "$message" is not treated as network expiry', () {
        final failure = classifyPlaybackFailure(message, isCloud: true);
        expect(failure.kind, PlaybackFailureKind.decoder);
        expect(failure.canRetry, isTrue);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
  });

  group('audio settings and privacy', () {
    test('audio focus failure has actionable safe copy', () {
      final failure = classifyPlaybackFailure(StateError('系统未授予音频焦点，暂时无法播放'));
      expect(failure.kind, PlaybackFailureKind.audioFocus);
      expect(failure.canRetry, isTrue);
      expect(failure.requiresSettings, isTrue);
      expect(failure.actionLabel, '检查音频设置');
    });
    for (final error in <Object>[
      const ReplayGainStateUnknownException(),
      StateError('响度状态未确认，请关闭响度补偿或重试'),
      'ReplayGain native property failed: https://private.test',
    ]) {
      test('ReplayGain ${error.runtimeType} preserves exact recovery copy', () {
        final failure = classifyPlaybackFailure(error, isCloud: true);
        expect(failure.kind, PlaybackFailureKind.audioProcessing);
        expect(failure.message, '响度状态未确认，请关闭响度补偿或重试');
        expect(failure.requiresSettings, isTrue);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
    for (final error in <Object>[
      StateError('播放引擎未确认倍速'),
      StateError('播放引擎未确认音调保持'),
      UnsupportedError('当前播放引擎不支持保持音调的倍速播放'),
      StateError('Equalizer filter application was not confirmed'),
      const EqualizerStateUnknownException(),
      StateError('音效状态未确认，请关闭音效或重试'),
    ]) {
      test('audio processing ${error.runtimeType} requires audio settings', () {
        final failure = classifyPlaybackFailure(error, isCloud: true);
        expect(failure.kind, PlaybackFailureKind.audioProcessing);
        expect(failure.requiresSettings, isTrue);
        expect(failure.refreshCloudSource, isFalse);
      });
    }
    test('URL query status numbers do not invent native HTTP failures', () {
      final failure = classifyPlaybackFailure(
        'Failed to open https://private.test/audio?status=401&signature=expired',
        isCloud: true,
      );
      expect(failure.kind, PlaybackFailureKind.unknown);
      expect(failure.refreshCloudSource, isFalse);
    });
    test('raw credentials paths URLs and headers never enter presentation', () {
      for (final error in <Object>[
        'HTTP error 403 for https://private.test/audio?token=TOP_SECRET '
            'Authorization: Bearer TOP_SECRET User-Agent: TOP_SECRET',
        StateError(r'private error at C:\TOP_SECRET\song.mp3'),
        const FileSystemException('TOP_SECRET', '/TOP_SECRET/song'),
        const AndroidSafException('TOP_SECRET', 'TOP_SECRET', 'TOP_SECRET'),
        const Open115Exception(
          kind: Open115ErrorKind.apiError,
          message: 'TOP_SECRET',
        ),
        const FormatException('TOP_SECRET'),
      ]) {
        final failure = classifyPlaybackFailure(error, isCloud: true);
        final presentation =
            '${failure.title} ${failure.message} ${failure.actionLabel}';
        expect(presentation, isNot(contains('TOP_SECRET')));
        expect(presentation, isNot(contains('https://')));
        expect(presentation, isNot(contains('Authorization')));
        expect(presentation, isNot(contains('User-Agent')));
      }
    });
    test('unknown arbitrary object is safe without invoking toString', () {
      final failure = classifyPlaybackFailure(_HostileError());
      expect(failure.kind, PlaybackFailureKind.unknown);
      expect(failure.canRetry, isTrue);
      expect(failure.actionLabel, '重试');
      expect(failure.refreshCloudSource, isFalse);
    });
  });
}
