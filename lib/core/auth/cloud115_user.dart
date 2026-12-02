/// Authenticated 115 user profile returned by `/open/user/info`.
final class Cloud115User {
  const Cloud115User({
    required this.userId,
    required this.userName,
    this.avatarUrl,
    this.vipLevel = '',
    this.totalSpaceBytes = 0,
    this.usedSpaceBytes = 0,
  });

  final String userId;
  final String userName;
  final String? avatarUrl;
  final String vipLevel;
  final int totalSpaceBytes;
  final int usedSpaceBytes;

  factory Cloud115User.fromJson(Map<String, dynamic> json) {
    final rtSpace = json['rt_space_info'];
    int parseSpace(Object? container, String key) {
      if (container is! Map) return 0;
      final nested = container[key];
      if (nested is! Map) return 0;
      final size = nested['size'];
      if (size is int) return size;
      if (size is num) return size.toInt();
      return int.tryParse('$size') ?? 0;
    }

    final vipInfo = json['vip_info'];
    final vipLevel = vipInfo is Map
        ? (vipInfo['level_name']?.toString() ?? '')
        : '';

    final faceM = json['user_face_m']?.toString() ?? '';
    final faceS = json['user_face_s']?.toString() ?? '';
    final avatar = faceM.isNotEmpty ? faceM : (faceS.isNotEmpty ? faceS : null);

    return Cloud115User(
      userId: '${json['user_id'] ?? ''}',
      userName: (json['user_name']?.toString() ?? '').trim(),
      avatarUrl: avatar,
      vipLevel: vipLevel,
      totalSpaceBytes: parseSpace(rtSpace, 'all_total'),
      usedSpaceBytes: parseSpace(rtSpace, 'all_use'),
    );
  }
}
