import 'package:flutter/material.dart';

import '../domain/offline_downloads.dart';
import '../domain/offline_storage_budget.dart';

/// Device storage controls use the same confirmed-write pattern as audio
/// settings: the displayed quota changes only after storage acknowledges it.
class OfflineStoragePanel extends StatefulWidget {
  const OfflineStoragePanel({super.key, this.downloads});

  final OfflineDownloads? downloads;

  @override
  State<OfflineStoragePanel> createState() => _OfflineStoragePanelState();
}

class _OfflineStoragePanelState extends State<OfflineStoragePanel> {
  bool _busy = false;
  String? _error;
  int _changeGeneration = 0;

  Future<void> _setQuota(int selected) async {
    final downloads = widget.downloads;
    if (_busy ||
        downloads == null ||
        downloads.connectionState != OfflineConnectionState.ready) {
      return;
    }
    final generation = ++_changeGeneration;
    setState(() {
      _busy = true;
      _error = null;
    });
    final value = selected == 0 ? null : selected;
    try {
      await downloads.setStorageQuotaBytes(value);
    } catch (_) {
      if (!mounted || generation != _changeGeneration) return;
      _error = value != null && value < downloads.storageCommittedBytes
          ? '限额小于已占用和已预留的空间，请先在离线页面移除不需要的副本或取消待下载任务。'
          : '离线存储限额未能保存，请重试。';
    } finally {
      if (mounted && generation == _changeGeneration) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  void didUpdateWidget(covariant OfflineStoragePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.downloads, oldWidget.downloads)) {
      _changeGeneration++;
      _busy = false;
      _error = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloads = widget.downloads;
    return ListenableBuilder(
      listenable: downloads ?? const _NoStorageChanges(),
      builder: (context, _) {
        final theme = Theme.of(context);
        final secondary = theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        );
        final quota = downloads?.storageQuotaBytes ?? 0;
        final options = {
          ...OfflineStorageBudget.presets,
          if (!OfflineStorageBudget.presets.containsKey(quota))
            quota: '当前限额（${formatOfflineBytes(quota)}）',
        };
        return Column(
          key: const ValueKey('offline-storage-panel'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '离线存储',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_busy)
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      semanticsLabel: '正在保存下载限额',
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              switch (downloads?.connectionState) {
                null => '此会话未启用离线存储。',
                OfflineConnectionState.initializing => '正在连接离线存储…',
                OfflineConnectionState.unavailable => '离线存储暂不可用，原有下载记录已保留。',
                OfflineConnectionState.closed => '离线存储连接已关闭，下载记录不会因此移除。',
                OfflineConnectionState.ready =>
                  '已占用和已预留 ${formatOfflineBytes(downloads!.storageCommittedBytes)}，包含未完成下载。',
              },
              key: const ValueKey('offline-storage-committed'),
              style: secondary,
            ),
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: DropdownButtonFormField<int>(
                key: ValueKey('offline-quota-$quota-$_busy'),
                initialValue: quota,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '下载空间限额'),
                items: [
                  for (final option in options.entries)
                    DropdownMenuItem(
                      value: option.key,
                      child: Text(option.value),
                    ),
                ],
                onChanged:
                    downloads?.connectionState !=
                            OfflineConnectionState.ready ||
                        _busy
                    ? null
                    : (value) {
                        if (value != null) _setQuota(value);
                      },
              ),
            ),
            const SizedBox(height: 8),
            Text('达到限额后停止新增下载，已有副本不会自动删除。', style: secondary),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                key: const ValueKey('offline-storage-error'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _NoStorageChanges implements Listenable {
  const _NoStorageChanges();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}
