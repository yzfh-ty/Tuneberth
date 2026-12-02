enum Open115ErrorKind {
  network,
  authExpired,
  permissionDenied,
  rateLimited,
  notFound,
  cancelled,
  apiError,
}

final class Open115Exception implements Exception {
  const Open115Exception({
    required this.kind,
    required this.message,
    this.code,
    this.httpStatus,
  });

  final Open115ErrorKind kind;
  final String message;
  final int? code;
  final int? httpStatus;

  bool get isAuthCode =>
      code == 99 ||
      (code != null && code.toString().startsWith('401')) ||
      kind == Open115ErrorKind.authExpired;

  @override
  String toString() {
    final codePart = code == null ? '' : ' (code: $code)';
    return 'Open115Exception[$kind]$codePart: $message';
  }
}
