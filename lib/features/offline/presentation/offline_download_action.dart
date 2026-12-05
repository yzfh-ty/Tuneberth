import 'package:flutter/material.dart';

import '../../library/domain/music_track.dart';
import '../domain/offline_downloads.dart';

/// Shared menu state keeps library, favorites and playlist entry points aligned.
String? offlineDownloadLabel(OfflineDownloads? downloads, MusicTrack track) {
  if (downloads == null || !track.isCloud) return null;
  if (downloads.connectionState != OfflineConnectionState.ready) {
    return switch (downloads.connectionState) {
      OfflineConnectionState.initializing => '正在连接离线存储…',
      OfflineConnectionState.unavailable => '离线存储暂不可用',
      OfflineConnectionState.closed => '离线存储连接已关闭',
      OfflineConnectionState.ready => null,
    };
  }
  final entry = downloads.entryFor(track);
  if (entry?.isComplete ?? false) return '已离线';
  if (entry?.isPaused ?? false) return '继续下载';
  if (entry?.isActive ?? false) return '下载中…';
  return '下载到本机';
}

VoidCallback? offlineDownloadCallback(
  BuildContext context,
  OfflineDownloads? downloads,
  MusicTrack track,
) {
  if (downloads == null ||
      !track.isCloud ||
      downloads.connectionState != OfflineConnectionState.ready) {
    return null;
  }
  final entry = downloads.entryFor(track);
  if ((entry?.isComplete ?? false) || (entry?.isActive ?? false)) return null;
  return () async {
    try {
      if (downloads.connectionState != OfflineConnectionState.ready) return;
      final current = downloads.entryFor(track);
      if ((current?.isComplete ?? false) || (current?.isActive ?? false)) {
        return;
      }
      final resuming = current?.isPaused ?? false;
      if (current == null) {
        await downloads.enqueue(track);
      } else if (resuming) {
        await downloads.resume(current.id);
      } else {
        await downloads.retry(current.id);
      }
      final confirmed = downloads.entryFor(track);
      if (context.mounted &&
          confirmed != null &&
          (confirmed.isActive || confirmed.isComplete)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              resuming ? '已继续下载，可在“离线”中查看进度。' : '已加入离线下载，可在“离线”中查看进度。',
            ),
          ),
        );
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法添加下载，请确认 115 账号已连接后重试。')),
        );
      }
    }
  };
}
