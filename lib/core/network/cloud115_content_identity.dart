import 'dart:convert';

/// Strict content facts from a current authenticated file-info request. This
/// model deliberately has no pick code, URL, credentials or cached metadata.
final class Cloud115FileContent {
  Cloud115FileContent({
    required this.fileId,
    required String sha1,
    required this.byteSize,
  }) : sha1 = sha1.toLowerCase() {
    if (!_text(fileId, 512) ||
        sha1.length != 40 ||
        !RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(sha1) ||
        byteSize <= 0 ||
        byteSize > maximumInteger) {
      throw const FormatException('115 文件内容信息无效');
    }
  }

  static const maximumInteger = 9007199254740991;
  final String fileId;
  final String sha1;
  final int byteSize;
  String get trackId => '115:$fileId';

  factory Cloud115FileContent.fromFolderInfoJson(
    Object? value, {
    required String expectedFileId,
  }) {
    if (value is! Map || !_text(expectedFileId, 512)) {
      throw const FormatException('115 文件内容信息无效');
    }
    final rawId = value['file_id'];
    final fileId = rawId is String
        ? rawId
        : rawId is int && rawId >= 0 && rawId <= maximumInteger
        ? rawId.toString()
        : null;
    final category = value['file_category'];
    final rawSize = value['size_byte'];
    final int? size;
    if (rawSize is int) {
      size = rawSize;
    } else if (rawSize is String && RegExp(r'^[0-9]+$').hasMatch(rawSize)) {
      size = int.tryParse(rawSize);
    } else {
      size = null;
    }
    final isFile =
        (category is int && category == 1) ||
        (category is String && category == '1');
    if (fileId != expectedFileId ||
        !isFile ||
        value['sha1'] is! String ||
        size == null) {
      throw const FormatException('115 文件内容信息无效');
    }
    return Cloud115FileContent(
      fileId: fileId!,
      sha1: value['sha1'] as String,
      byteSize: size,
    );
  }

  static String fileIdForTrack(String trackId) {
    if (!trackId.startsWith('115:') || !_text(trackId.substring(4), 512)) {
      throw const FormatException('115 歌曲身份无效');
    }
    return trackId.substring(4);
  }

  @override
  bool operator ==(Object other) =>
      other is Cloud115FileContent &&
      fileId == other.fileId &&
      sha1 == other.sha1 &&
      byteSize == other.byteSize;

  @override
  int get hashCode => Object.hash(fileId, sha1, byteSize);
}

/// Scope is issued by the account owner with the file response. Session epochs
/// are local to that owner; a UI facade never compares them to its own epoch.
/// [ownerBootId] is attached only by the receiving facade, never trusted from
/// the wire. Neither scope nor this DTO is a portable authorization token.
final class Cloud115ContentIdentity {
  Cloud115ContentIdentity({
    required this.file,
    required this.userId,
    required this.authorizationGeneration,
    required this.sessionEpoch,
    required this.appId,
    this.ownerBootId,
  }) {
    if (!_text(userId, 256) ||
        !_text(appId, 256) ||
        authorizationGeneration <= 0 ||
        authorizationGeneration > Cloud115FileContent.maximumInteger ||
        sessionEpoch < 0 ||
        sessionEpoch > Cloud115FileContent.maximumInteger ||
        (ownerBootId != null && !_text(ownerBootId!, 256))) {
      throw const FormatException('115 内容验证范围无效');
    }
  }

  final Cloud115FileContent file;
  final String userId;
  final int authorizationGeneration;
  final int sessionEpoch;
  final String appId;
  final String? ownerBootId;

  Cloud115ContentIdentity forOwnerBoot(String bootId) =>
      Cloud115ContentIdentity(
        file: file,
        userId: userId,
        authorizationGeneration: authorizationGeneration,
        sessionEpoch: sessionEpoch,
        appId: appId,
        ownerBootId: bootId,
      );

  bool hasSameAuthorityAs(Cloud115ContentIdentity other) =>
      userId == other.userId &&
      authorizationGeneration == other.authorizationGeneration &&
      sessionEpoch == other.sessionEpoch &&
      appId == other.appId &&
      ownerBootId == other.ownerBootId;

  Map<String, String> get sourceScope => Map.unmodifiable({
    'kind': 'cloud115',
    'fileId': file.fileId,
    'userId': userId,
    'authorizationGeneration': '$authorizationGeneration',
    'sessionEpoch': '$sessionEpoch',
    'appId': appId,
    'ownerBootId': ?ownerBootId,
  });
}

/// Optional capability: ordinary playback mocks and gateways need not support
/// persistent relinking. Implementations must bypass all known-track, download
/// and enrichment caches, and check current authority after the real request.
abstract interface class Cloud115FreshContentGateway {
  Future<Cloud115ContentIdentity> fetchFreshContentIdentity(
    String trackId, {
    bool Function()? isCancelled,
  });

  bool isContentIdentityCurrent(Cloud115ContentIdentity identity);
}

bool _text(String value, int maximum) =>
    value.isNotEmpty &&
    value.length <= maximum &&
    value.trim() == value &&
    !value.contains(RegExp(r'[\x00-\x1f\x7f]')) &&
    utf8.decode(utf8.encode(value)) == value;
