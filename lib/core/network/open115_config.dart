/// OpenList's public 115 OpenAPI AppID and endpoint constants.
abstract final class Open115Config {
  /// Default 115 OpenAPI AppID from OpenList.
  static const String defaultAppId = '100197303';

  static const String apiBaseUrl = 'https://proapi.115.com';
  static const String apiAuthUrl = 'https://passportapi.115.com';

  static const String authDeviceCodeUrl = '$apiAuthUrl/open/authDeviceCode';
  static const String qrCodeStatusUrl = 'https://qrcodeapi.115.com/get/status/';
  static const String deviceCodeToTokenUrl =
      '$apiAuthUrl/open/deviceCodeToToken';
  static const String refreshTokenUrl = '$apiAuthUrl/open/refreshToken';

  static const String userInfoUrl = '$apiBaseUrl/open/user/info';
  static const String listFilesUrl = '$apiBaseUrl/open/ufile/files';
  static const String folderInfoUrl = '$apiBaseUrl/open/folder/get_info';
  static const String searchFilesUrl = '$apiBaseUrl/open/ufile/search';
  static const String downloadUrl = '$apiBaseUrl/open/ufile/downurl';

  /// Default User-Agent used for both `downurl` requests and media playback.
  static const String defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Tuneberth/0.1.0';

  /// Supported audio file extensions (lowercase, without leading dot).
  static const Set<String> audioExtensions = {
    'mp3',
    'flac',
    'wav',
    'm4a',
    'aac',
    'ogg',
    'opus',
    'wma',
    'alac',
    'ape',
    'aiff',
    'aif',
    'wv',
    'dsf',
    'dff',
    'mp4a',
  };

  static const Set<String> losslessExtensions = {
    'flac',
    'wav',
    'alac',
    'ape',
    'aiff',
    'aif',
    'wv',
    'dsf',
    'dff',
  };

  static bool isAudioFileName(String fileName, [String? extensionHint]) {
    final hint = (extensionHint ?? '').trim().toLowerCase().replaceFirst(
      RegExp(r'^\.'),
      '',
    );
    if (hint.isNotEmpty && audioExtensions.contains(hint)) {
      return true;
    }
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot == fileName.length - 1) return false;
    final ext = fileName.substring(dot + 1).toLowerCase();
    return audioExtensions.contains(ext);
  }
}
