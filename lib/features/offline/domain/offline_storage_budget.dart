abstract final class OfflineStorageBudget {
  static const gibibyte = 1024 * 1024 * 1024;
  static const presets = <int, String>{
    0: '不限额',
    gibibyte: '1 GB',
    5 * gibibyte: '5 GB',
    10 * gibibyte: '10 GB',
    20 * gibibyte: '20 GB',
    50 * gibibyte: '50 GB',
  };
}

String formatOfflineBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
