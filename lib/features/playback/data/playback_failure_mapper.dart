import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../../core/network/open115_exception.dart';
import '../../library/data/android_saf_library.dart';
import '../../library/domain/music_track.dart';
import '../../offline/domain/offline_downloads.dart';
import '../domain/equalizer_settings.dart';
import '../domain/playback_failure.dart';
import '../domain/replay_gain_settings.dart';

/// Converts transport, platform and native-player failures into fixed copy.
/// Raw exception text is used only for classification and is never returned.
PlaybackFailure classifyPlaybackFailure(
  Object error, {
  bool isCloud = false,
  bool isOffline = false,
  bool isContentUri = false,
}) {
  if (error is UnresolvedMediaSourceException) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.permission,
      title: '歌曲待重新关联',
      message: '歌曲信息已保留，请先重新关联音乐来源后播放。',
    );
  }
  final mayRefreshSource = isCloud && !isOffline && !isContentUri;
  if (error is OfflineDownloadsUnavailableException) {
    return const PlaybackFailure(
      kind: PlaybackFailureKind.unknown,
      title: '离线存储暂不可用',
      message: '下载记录已保留，请等待离线存储恢复后重试播放。',
      canRetry: true,
    );
  }
  if (error is Open115Exception) {
    if (error.isAuthCode || error.httpStatus == 401) {
      return _authentication;
    }
    return switch (error.kind) {
      Open115ErrorKind.authExpired => _authentication,
      Open115ErrorKind.permissionDenied => _permission(isCloud: true),
      Open115ErrorKind.notFound => _missing(isCloud: true),
      Open115ErrorKind.cancelled => _cancelled,
      // API errors are not native playback failures. Re-resolving the same
      // media URL must not become a loop around an account/API failure.
      Open115ErrorKind.network => _network(),
      Open115ErrorKind.rateLimited => const PlaybackFailure(
        kind: PlaybackFailureKind.network,
        title: '请求过于频繁',
        message: '115 暂时限制了请求，请稍后重试。',
        canRetry: true,
      ),
      Open115ErrorKind.apiError =>
        error.httpStatus == 403
            ? _permission(isCloud: true)
            : (error.httpStatus == 404
                  ? _missing(isCloud: true)
                  : (error.httpStatus != null && error.httpStatus! >= 500
                        ? _network()
                        : _unknown)),
    };
  }

  if (error is AndroidSafException) {
    if (error.isCancelled) return _cancelled;
    if (error.needsAuthorization ||
        const {
          'PERMISSION_DENIED',
          'SECURITY_ERROR',
          'SECURITY_EXCEPTION',
        }.contains(error.code)) {
      return _permission(isContentUri: true);
    }
    if (const {
      'NOT_FOUND',
      'FILE_NOT_FOUND',
      'DOCUMENT_NOT_FOUND',
    }.contains(error.code)) {
      return _missing(isContentUri: true);
    }
    return _unknown;
  }

  if (error is ReplayGainStateUnknownException) return _replayGain;
  if (error is EqualizerStateUnknownException) return _audioProcessing;

  if (error is FileSystemException) {
    final code = error.osError?.errorCode;
    if (code == 2 || code == 3) {
      return _missing(
        isCloud: isCloud,
        isOffline: isOffline,
        isContentUri: isContentUri,
      );
    }
    if (code == 5 || code == 13) {
      return _permission(isCloud: isCloud, isContentUri: isContentUri);
    }
    // Some providers omit errno but include the standard OS diagnostic.
    final classified = _classifyText(
      '${error.message} ${error.osError?.message ?? ''}',
      isCloud: isCloud,
      isOffline: isOffline,
      isContentUri: isContentUri,
      mayRefreshSource: false,
    );
    return classified ?? _unknown;
  }

  if (error is TimeoutException ||
      error is SocketException ||
      error is http.ClientException ||
      error is TlsException) {
    return _network(refreshCloudSource: mayRefreshSource);
  }
  if (error is HttpException) {
    return _classifyText(
          error.message,
          isCloud: isCloud,
          isOffline: isOffline,
          isContentUri: isContentUri,
          mayRefreshSource: mayRefreshSource,
        ) ??
        _network(refreshCloudSource: mayRefreshSource);
  }

  // Avoid calling arbitrary toString implementations or displaying any raw
  // payload. These are the forms used by the native engine and our adapters.
  final text = switch (error) {
    String value => value,
    StateError value => value.message.toString(),
    UnsupportedError value => value.message ?? '',
    _ => '',
  };
  return _classifyText(
        text,
        isCloud: isCloud,
        isOffline: isOffline,
        isContentUri: isContentUri,
        mayRefreshSource: mayRefreshSource,
      ) ??
      _unknown;
}

PlaybackFailure? _classifyText(
  String raw, {
  required bool isCloud,
  required bool isOffline,
  required bool isContentUri,
  required bool mayRefreshSource,
}) {
  // A status code or word in a signed URL must not classify the error itself.
  final text = raw
      .replaceAll(
        RegExp(r'\b[a-z][a-z0-9+.-]*://\S+', caseSensitive: false),
        ' ',
      )
      .toLowerCase();
  bool containsAny(List<String> patterns) => patterns.any(text.contains);

  if (containsAny(['cancelled', 'canceled', '已取消'])) return _cancelled;
  if (isCloud && containsAny(['账号状态已改变'])) return _authentication;
  if (containsAny(['音频焦点', 'audio focus', 'audiofocus'])) {
    return _audioFocus;
  }
  if (containsAny(['响度状态未确认', 'replaygain', 'replay gain'])) {
    return _replayGain;
  }
  if (containsAny([
    '播放引擎未确认倍速',
    '倍速状态未确认',
    '音调保持',
    '保持音调',
    'audio-pitch-correction',
  ])) {
    return _playbackRate;
  }
  if (containsAny([
    '均衡器',
    'equalizer',
    'audio filter',
    'filter application was not confirmed',
    '音效状态未确认',
  ])) {
    return _audioProcessing;
  }
  if (_httpStatus(text, 404) ||
      containsAny([
        'no such file or directory',
        'file not found',
        'file does not exist',
        'cannot find the file',
        '音频文件不存在',
        '离线文件不存在',
        '离线文件缺失',
        '离线文件校验失败',
        '文件已删除',
        '文件已移除',
      ])) {
    return _missing(
      isCloud: isCloud,
      isOffline: isOffline,
      isContentUri: isContentUri,
    );
  }
  if (_httpStatus(text, 401) ||
      _httpStatus(text, 403) ||
      RegExp(r'signature[\s_-]+(?:(?:has|is)[\s_-]+)?expired').hasMatch(text) ||
      containsAny([
        'signature expired',
        'signature has expired',
        'signature is expired',
        'expired signature',
        'url has expired',
        'url expired',
        'expired url',
        'link has expired',
        'request has expired',
        'expired token',
        '签名已过期',
        '签名过期',
        '链接已过期',
        '直链已过期',
      ])) {
    return _network(
      refreshCloudSource: mayRefreshSource,
      expiredSource: mayRefreshSource,
    );
  }
  if (containsAny([
    'permission denied',
    'access denied',
    'access is denied',
    'operation not permitted',
    'securityexception',
    '没有读取权限',
    '无权访问',
    '读取授权已失效',
    '未获得读取授权',
  ])) {
    return _permission(isCloud: isCloud, isContentUri: isContentUri);
  }
  if (containsAny([
        'timed out',
        'timeout',
        'network is unreachable',
        'network unreachable',
        'connection refused',
        'connection reset',
        'connection aborted',
        'connection failed',
        'connection closed',
        'failed to resolve',
        'could not resolve',
        'no such host',
        'temporary failure in name resolution',
        'tls handshake',
        'ssl handshake',
        '网络连接失败',
        '网络不可用',
        '网络超时',
        '请求超时',
      ]) ||
      RegExp(
        r'\bhttp(?:/\d(?:\.\d)?)?\s*(?:error|status)?\s*[:=-]?\s*[45]\d\d\b',
      ).hasMatch(text) ||
      RegExp(r'\bserver returned\s*[45]\d\d\b').hasMatch(text)) {
    return _network(refreshCloudSource: mayRefreshSource);
  }
  if (containsAny([
        'decoder',
        'decoding failed',
        'decode error',
        'failed to decode',
        'unsupported codec',
        'unsupported format',
        'codec not found',
        'no suitable decoder',
        'failed to recognize file format',
        'unrecognized file format',
        'invalid data found when processing input',
        '解码失败',
        '无法解码',
        '不支持的音频格式',
        '不支持的编码',
      ]) ||
      RegExp(
        r'codec[^\r\n]{0,80}(?:not supported|not found)|'
        r'(?:unsupported|unknown)\s+(?:audio\s+)?codec',
      ).hasMatch(text)) {
    return _decoder;
  }
  return null;
}

bool _httpStatus(String text, int status) => RegExp(
  '\\b(?:http(?:/\\d(?:\\.\\d)?)?\\s*(?:error|status(?:\\s+code)?)?'
  '\\s*[:=-]?\\s*$status\\b|server returned\\s*$status\\b|'
  '$status\\s+(?:unauthorized|forbidden|not found)\\b)',
).hasMatch(text);

const _authentication = PlaybackFailure(
  kind: PlaybackFailureKind.authentication,
  title: '115 授权已失效',
  message: '请在设置中重新连接 115 账号后播放。',
  requiresSettings: true,
);

PlaybackFailure _permission({
  bool isCloud = false,
  bool isContentUri = false,
}) => PlaybackFailure(
  kind: PlaybackFailureKind.permission,
  title: '没有读取权限',
  message: isContentUri
      ? '请在设置中重新授权音乐目录，再尝试播放。'
      : (isCloud ? '当前账号没有读取此文件的权限，请检查账号与文件权限。' : '请检查音乐目录的读取权限，或在设置中重新选择目录。'),
  requiresSettings: true,
);

PlaybackFailure _missing({
  bool isCloud = false,
  bool isOffline = false,
  bool isContentUri = false,
}) => PlaybackFailure(
  kind: PlaybackFailureKind.notFound,
  title: isOffline ? '离线文件不可用' : '找不到音频文件',
  message: isOffline
      ? '离线文件已丢失或校验失败，请在离线下载中重新下载。'
      : (isCloud
            ? '云端文件可能已移动或删除，请同步音乐库后重试。'
            : (isContentUri ? '文档已移动或删除，请重新扫描音乐目录。' : '文件可能已移动或删除，请重新扫描音乐目录。')),
);

PlaybackFailure _network({
  bool refreshCloudSource = false,
  bool expiredSource = false,
}) => PlaybackFailure(
  kind: PlaybackFailureKind.network,
  title: expiredSource ? '播放链接暂时不可用' : '网络连接失败',
  message: expiredSource ? '播放链接可能已过期，请重试以获取新的链接。' : '请检查网络连接，稍后重试播放。',
  canRetry: true,
  refreshCloudSource: refreshCloudSource,
);

const _decoder = PlaybackFailure(
  kind: PlaybackFailureKind.decoder,
  title: '无法解码音频',
  message: '音频格式不受支持或文件已损坏，请重试或选择其他音频文件。',
  canRetry: true,
);
const _audioFocus = PlaybackFailure(
  kind: PlaybackFailureKind.audioFocus,
  title: '暂时无法使用音频输出',
  message: '系统未授予音频焦点，请结束其他音频占用后重试。',
  canRetry: true,
  requiresSettings: true,
);
const _replayGain = PlaybackFailure(
  kind: PlaybackFailureKind.audioProcessing,
  title: '响度设置需要确认',
  message: '响度状态未确认，请关闭响度补偿或重试',
  requiresSettings: true,
);
const _playbackRate = PlaybackFailure(
  kind: PlaybackFailureKind.audioProcessing,
  title: '倍速设置需要确认',
  message: '倍速状态未确认，请在音频设置中恢复正常速度或重试。',
  requiresSettings: true,
);
const _audioProcessing = PlaybackFailure(
  kind: PlaybackFailureKind.audioProcessing,
  title: '音频设置需要检查',
  message: '音频处理未能正常启用，请检查或关闭相关音频设置后重试。',
  requiresSettings: true,
);
const _cancelled = PlaybackFailure(
  kind: PlaybackFailureKind.cancelled,
  title: '播放已取消',
  message: '本次播放操作已取消。',
);
const _unknown = PlaybackFailure(
  kind: PlaybackFailureKind.unknown,
  title: '暂时无法播放',
  message: '播放未能完成，请重试；如果问题持续，请检查音频文件和播放设置。',
  canRetry: true,
);
