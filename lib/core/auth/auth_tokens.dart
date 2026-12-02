import 'dart:convert';

/// Credentials issued by the official authorization flow.
///
/// Token values must not be included in logs, UI state, or music databases.
final class AuthTokens {
  const AuthTokens({
    required this.accessToken,
    required this.refreshToken,
    this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime? expiresAt;

  bool get hasAccessToken => accessToken.trim().isNotEmpty;
  bool get hasRefreshToken => refreshToken.trim().isNotEmpty;
  bool get hasAnyToken => hasAccessToken || hasRefreshToken;

  bool isExpiringSoon([Duration leeway = const Duration(minutes: 5)]) {
    final expiry = expiresAt;
    if (expiry == null) return false;
    return DateTime.now().isAfter(expiry.subtract(leeway));
  }

  AuthTokens copyWith({
    String? accessToken,
    String? refreshToken,
    DateTime? expiresAt,
    bool clearExpiresAt = false,
  }) {
    return AuthTokens(
      accessToken: accessToken ?? this.accessToken,
      refreshToken: refreshToken ?? this.refreshToken,
      expiresAt: clearExpiresAt ? null : (expiresAt ?? this.expiresAt),
    );
  }

  Map<String, Object?> toJson() => {
    'access_token': accessToken,
    'refresh_token': refreshToken,
    if (expiresAt != null) 'expires_at': expiresAt!.toUtc().toIso8601String(),
  };

  String toJsonString() => jsonEncode(toJson());

  static AuthTokens? fromJsonString(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final access = (decoded['access_token'] as String? ?? '').trim();
      final refresh = (decoded['refresh_token'] as String? ?? '').trim();
      if (access.isEmpty && refresh.isEmpty) return null;
      final expiresRaw = decoded['expires_at'] as String?;
      final expiresAt = expiresRaw == null || expiresRaw.isEmpty
          ? null
          : DateTime.tryParse(expiresRaw)?.toLocal();
      return AuthTokens(
        accessToken: access,
        refreshToken: refresh,
        expiresAt: expiresAt,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  String toString() => 'AuthTokens(redacted)';
}
