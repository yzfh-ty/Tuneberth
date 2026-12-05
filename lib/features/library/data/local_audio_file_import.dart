import '../domain/music_track.dart';

/// A path-free summary of an explicit file selection. Repository/controller
/// results expose only tracks whose library transaction has completed.
final class LocalAudioImportResult {
  LocalAudioImportResult({
    Iterable<MusicTrack> tracks = const [],
    this.duplicateCount = 0,
    this.unsupportedCount = 0,
    this.excludedCount = 0,
    this.unavailableCount = 0,
    this.changedCount = 0,
    this.errorCount = 0,
    this.cancelledCount = 0,
  }) : tracks = List<MusicTrack>.unmodifiable(tracks);

  /// Successful tracks, in first-selection order, without duplicate paths.
  final List<MusicTrack> tracks;
  final int duplicateCount;
  final int unsupportedCount;
  final int excludedCount;
  final int unavailableCount;
  final int changedCount;
  final int errorCount;
  final int cancelledCount;

  int get importedCount => tracks.length;
  int get failedCount => unavailableCount + changedCount + errorCount;
  int get skippedCount => duplicateCount + excludedCount + cancelledCount;
  int get selectedCount =>
      importedCount + failedCount + unsupportedCount + skippedCount;

  /// Suitable for UI feedback; never includes raw file/provider exceptions.
  String get message {
    if (selectedCount == 0) return '未选择音频文件';
    final parts = <String>[
      if (tracks.isNotEmpty) '已导入 ${tracks.length} 首歌曲',
      if (duplicateCount > 0) '跳过 $duplicateCount 个重复文件',
      if (unsupportedCount > 0) '$unsupportedCount 个文件格式不支持',
      if (excludedCount > 0) '跳过 $excludedCount 个托管离线文件',
      if (unavailableCount > 0) '$unavailableCount 个文件不存在或无法读取',
      if (changedCount > 0) '$changedCount 个文件在读取期间发生变化，请重试',
      if (errorCount > 0) '$errorCount 个文件导入失败，请重试',
      if (cancelledCount > 0) '$cancelledCount 个文件已取消导入',
    ];
    return parts.join('；');
  }

  /// A cancelled/failed transaction must not advertise staged tracks as saved.
  LocalAudioImportResult withoutStagedTracks({required bool cancelled}) =>
      LocalAudioImportResult(
        duplicateCount: duplicateCount,
        unsupportedCount: unsupportedCount,
        excludedCount: excludedCount,
        unavailableCount: unavailableCount,
        changedCount: changedCount,
        errorCount: errorCount + (cancelled ? 0 : tracks.length),
        cancelledCount: cancelledCount + (cancelled ? tracks.length : 0),
      );
}

/// Standalone membership uses the existing source column and keeps the stable
/// track ID, so overlapping folder scans retain favorites/playlists/history.
abstract final class LocalAudioFileImport {
  static const standaloneSourceIdPrefix = 'standalone:';

  static bool isStandalone(MusicTrack track) =>
      track.sourceType == MusicSourceType.local &&
      track.sourceId.startsWith(standaloneSourceIdPrefix);

  static MusicTrack standalone(MusicTrack track) {
    if (track.sourceType != MusicSourceType.local || track.isTemporary) {
      throw ArgumentError('单文件导入只能包含有持久读取权限的本地音频');
    }
    return track.copyWith(sourceId: '$standaloneSourceIdPrefix${track.id}');
  }
}
