/// Result of `POST /open/authDeviceCode` for PKCE QR authorization.
final class Open115DeviceCode {
  const Open115DeviceCode({
    required this.uid,
    required this.time,
    required this.qrCodeContent,
    required this.sign,
    required this.codeVerifier,
  });

  final String uid;
  final int time;
  final String qrCodeContent;
  final String sign;
  final String codeVerifier;
}

enum Open115QrStatusKind { waiting, scanned, confirmed, expired, cancelled }

final class Open115QrStatus {
  const Open115QrStatus({
    required this.statusCode,
    required this.kind,
    this.message = '',
  });

  final int statusCode;
  final Open115QrStatusKind kind;
  final String message;

  factory Open115QrStatus.fromCode(int code, [String message = '']) {
    final kind = switch (code) {
      0 => Open115QrStatusKind.waiting,
      1 => Open115QrStatusKind.scanned,
      2 => Open115QrStatusKind.confirmed,
      -1 => Open115QrStatusKind.expired,
      -2 => Open115QrStatusKind.cancelled,
      _ => Open115QrStatusKind.waiting,
    };
    return Open115QrStatus(statusCode: code, kind: kind, message: message);
  }
}

/// Raw file or folder entry returned by `/open/ufile/files` or `/open/ufile/search`.
final class Open115FileItem {
  const Open115FileItem({
    required this.fileId,
    required this.parentId,
    required this.fileName,
    required this.isDirectory,
    this.pickCode = '',
    this.sha1 = '',
    this.fileSize = 0,
    this.extension = '',
    this.modifiedAt = 0,
    this.playLongSeconds = 0,
    this.thumbnailUrl = '',
  });

  final String fileId;
  final String parentId;
  final String fileName;
  final bool isDirectory;
  final String pickCode;
  final String sha1;
  final int fileSize;
  final String extension;
  final int modifiedAt;
  final int playLongSeconds;
  final String thumbnailUrl;

  factory Open115FileItem.fromListJson(Map<String, dynamic> json) {
    final fc = '${json['fc'] ?? '1'}';
    final name = (json['fn']?.toString() ?? '').trim();
    final ico = (json['ico']?.toString() ?? '').trim().toLowerCase();
    final ext = ico.isNotEmpty ? ico : _extractExtension(name);
    final upt = _asInt(json['upt']);
    final uet = _asInt(json['uet']);
    final uppt = _asInt(json['uppt']);
    final modified = upt > 0 ? upt : (uet > 0 ? uet : uppt);

    return Open115FileItem(
      fileId: '${json['fid'] ?? ''}',
      parentId: '${json['pid'] ?? '0'}',
      fileName: name,
      isDirectory: fc == '0',
      pickCode: (json['pc']?.toString() ?? '').trim(),
      sha1: (json['sha1']?.toString() ?? '').trim(),
      fileSize: _asInt(json['fs']),
      extension: ext,
      modifiedAt: modified,
      playLongSeconds: _asInt(json['play_long']),
      thumbnailUrl: (json['thumb']?.toString() ?? '').trim(),
    );
  }

  factory Open115FileItem.fromSearchJson(Map<String, dynamic> json) {
    final fc = '${json['file_category'] ?? '1'}';
    final name = (json['file_name']?.toString() ?? '').trim();
    final ico = (json['ico']?.toString() ?? '').trim().toLowerCase();
    final ext = ico.isNotEmpty ? ico : _extractExtension(name);

    return Open115FileItem(
      fileId: '${json['file_id'] ?? ''}',
      parentId: '${json['parent_id'] ?? '0'}',
      fileName: name,
      isDirectory: fc == '0',
      pickCode: (json['pick_code']?.toString() ?? '').trim(),
      sha1: (json['sha1']?.toString() ?? '').trim(),
      fileSize: _asInt(json['file_size']),
      extension: ext,
      modifiedAt: _asInt(json['user_utime']),
    );
  }

  factory Open115FileItem.fromFolderInfoJson(Map<String, dynamic> json) {
    final fc = '${json['file_category'] ?? '0'}';
    final name = (json['file_name']?.toString() ?? '').trim();
    return Open115FileItem(
      fileId: '${json['file_id'] ?? ''}',
      parentId: '0',
      fileName: name,
      isDirectory: fc == '0',
      pickCode: (json['pick_code']?.toString() ?? '').trim(),
      sha1: (json['sha1']?.toString() ?? '').trim(),
      fileSize: _asInt(json['size_byte']),
      extension: _extractExtension(name),
      modifiedAt: _asInt(json['utime']),
      playLongSeconds: _asInt(json['play_long']),
    );
  }

  static int _asInt(Object? value) {
    if (value == null) return 0;
    if (value is int) return value;
    if (value is num) return value.toInt();
    final raw = value.toString().trim();
    return int.tryParse(raw) ?? double.tryParse(raw)?.toInt() ?? 0;
  }

  static String _extractExtension(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }
}

final class Open115FilePage {
  const Open115FilePage({
    required this.items,
    required this.totalCount,
    required this.offset,
    required this.limit,
  });

  final List<Open115FileItem> items;
  final int totalCount;
  final int offset;
  final int limit;
}

final class Open115DownloadInfo {
  const Open115DownloadInfo({
    required this.fileId,
    required this.fileName,
    required this.fileSize,
    required this.pickCode,
    required this.url,
    required this.userAgent,
  });

  final String fileId;
  final String fileName;
  final int fileSize;
  final String pickCode;
  final Uri url;
  final String userAgent;
}

/// Lightweight folder item for browsing/picking a 115 root directory.
final class CloudFolder {
  const CloudFolder({
    required this.id,
    required this.parentId,
    required this.name,
  });

  final String id;
  final String parentId;
  final String name;
}
