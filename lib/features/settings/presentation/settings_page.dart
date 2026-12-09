import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../../app/desktop_shell_controller.dart';
import '../../../core/auth/cloud115_account.dart';
import '../../../core/network/open115_config.dart';
import '../../../core/network/cloud115_gateway.dart';
import '../../../core/storage/app_preferences.dart';
import '../../library/presentation/library_controller.dart';
import '../../library/data/android_saf_library.dart';
import '../../playback/presentation/equalizer_controller.dart';
import '../../playback/presentation/equalizer_panel.dart';
import '../../playback/presentation/replay_gain_controller.dart';
import '../../playback/presentation/replay_gain_panel.dart';
import '../../playback/presentation/crossfade_controller.dart';
import '../../playback/presentation/crossfade_panel.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../../playback/domain/system_media_health.dart';
import '../../playback/presentation/system_media_health_panel.dart';
import '../../offline/domain/offline_downloads.dart';
import '../../offline/presentation/offline_storage_panel.dart';
import '../../offline/presentation/offline_directory_controller.dart';
import '../../offline/presentation/offline_directory_panel.dart';
import '../../offline/presentation/android_offline_directory_controller.dart';
import '../../offline/presentation/android_offline_directory_panel.dart';
import 'cloud115_auth_dialog.dart';
import 'cloud115_account_actions.dart';
import 'cloud115_folder_dialog.dart';
import 'local_folder_relocation_button.dart';
import 'backup_export_panel.dart';
import 'backup_import_panel.dart';
import 'desktop_shell_panel.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.themeMode,
    required this.onThemeModeChanged,
    required this.authSession,
    required this.open115Gateway,
    required this.libraryController,
    required this.playbackCoordinator,
    this.preferences,
    this.safLibrary,
    this.equalizer,
    this.replayGain,
    this.crossfade,
    this.offlineDownloads,
    this.offlineDirectory,
    this.androidOfflineDirectory,
    this.applyAndroidOfflineStorage,
    this.onRelocateLocalFolder,
    this.relocationFolderPicker,
    this.captureBackupArchive,
    this.pickBackupArchive,
    this.prepareRestore,
    this.desktopShell,
  });

  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final Cloud115Account authSession;
  final Cloud115Gateway open115Gateway;
  final LibraryController libraryController;
  final PlaybackCoordinator playbackCoordinator;
  final AppPreferences? preferences;
  final AndroidSafLibrary? safLibrary;
  final EqualizerController? equalizer;
  final ReplayGainController? replayGain;
  final CrossfadeController? crossfade;
  final OfflineDownloads? offlineDownloads;
  final OfflineDirectoryController? offlineDirectory;
  final AndroidOfflineDirectoryController? androidOfflineDirectory;
  final AndroidOfflineStorageApply? applyAndroidOfflineStorage;
  final LocalFolderRelocator? onRelocateLocalFolder;
  final LocalRelocationFolderPicker? relocationFolderPicker;
  final Future<Uint8List> Function()? captureBackupArchive;
  final Future<Uint8List?> Function()? pickBackupArchive;
  final Future<void> Function(Uint8List bytes)? prepareRestore;
  final DesktopShellController? desktopShell;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: Listenable.merge([
        authSession,
        libraryController,
        playbackCoordinator,
        ?offlineDirectory,
      ]),
      builder: (context, _) {
        final user = authSession.user;
        final cloudSubtitle = authSession.isDisconnecting
            ? '正在清除本机登录信息…'
            : switch (authSession.status) {
                AuthStatus.restoring => '正在恢复 115 会话…',
                AuthStatus.authorizing => '正在等待 115 授权…',
                AuthStatus.connected =>
                  '已连接：${user?.userName.isNotEmpty == true ? user!.userName : user?.userId ?? '115 用户'} · 同步目录：${libraryController.cloudRootName}',
                AuthStatus.error =>
                  authSession.errorMessage ?? '115 连接异常，请重试或重新授权',
                AuthStatus.disconnected => '尚未连接账号',
              };

        final folders = libraryController.localFolders;
        final localFilesBusy =
            libraryController.isBusyWithLocalFiles ||
            (offlineDirectory?.busy ?? false);
        final devices = playbackCoordinator.audioDevices;
        final systemMediaHealth = playbackCoordinator.systemMediaHealth;

        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
          child: Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _SectionTitle('音乐来源'),
                  const SizedBox(height: 8),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.cloud_outlined),
                    title: const Text('115 网盘'),
                    subtitle: Text(cloudSubtitle),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 40, bottom: 8),
                    child: Cloud115AccountActions(
                      authSession: authSession,
                      isSyncing: libraryController.isScanningCloud,
                      onConnect: () => _openConnect115(context),
                      onPickFolder: () => _pickCloudFolder(context),
                      onSync: libraryController.syncCloud,
                      clearCloudData: libraryController.clearCloudData,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 40, bottom: 12),
                    child: Text(
                      'OpenAPI AppID：${authSession.appId}'
                      '${authSession.appId == Open115Config.defaultAppId ? '（OpenList 默认）' : ''}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.folder_outlined),
                    title: const Text('本地文件夹'),
                    subtitle: Text(
                      folders.isEmpty
                          ? '尚未添加音乐文件夹'
                          : '已添加 ${folders.length} 个本地文件夹',
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 40, bottom: 8),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (folders.isNotEmpty)
                          OutlinedButton(
                            onPressed: localFilesBusy
                                ? null
                                : libraryController.syncLocal,
                            child: Text(
                              libraryController.isScanningLocal
                                  ? '扫描中…'
                                  : '重新扫描',
                            ),
                          ),
                        OutlinedButton(
                          key: const ValueKey('add-local-folder-button'),
                          onPressed: localFilesBusy
                              ? null
                              : () => _pickLocalFolder(context),
                          child: const Text('添加文件夹'),
                        ),
                      ],
                    ),
                  ),
                  if (folders.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(left: 40, top: 4),
                      child: Column(
                        children: [
                          for (final folder in folders)
                            Row(
                              children: [
                                Expanded(
                                  child: folder.startsWith('content://')
                                      ? Text(
                                          Uri.parse(folder).pathSegments.last,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: theme
                                                    .colorScheme
                                                    .onSurfaceVariant,
                                              ),
                                        )
                                      : Tooltip(
                                          key: ValueKey(
                                            'local-folder-location-$folder',
                                          ),
                                          message: folder,
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                _localFolderDisplayName(folder),
                                                key: ValueKey(
                                                  'local-folder-name-$folder',
                                                ),
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style:
                                                    theme.textTheme.bodySmall,
                                              ),
                                              Text(
                                                folder,
                                                key: ValueKey(
                                                  'local-folder-path-$folder',
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.bodySmall
                                                    ?.copyWith(
                                                      color: theme
                                                          .colorScheme
                                                          .onSurfaceVariant,
                                                    ),
                                              ),
                                            ],
                                          ),
                                        ),
                                ),
                                if (safLibrary != null &&
                                    folder.startsWith('content://'))
                                  IconButton(
                                    tooltip: '重新授权此文件夹',
                                    icon: const Icon(
                                      Icons.folder_open_outlined,
                                      size: 18,
                                    ),
                                    onPressed: localFilesBusy
                                        ? null
                                        : () => _reauthorizeLocalFolder(
                                            context,
                                            folder,
                                          ),
                                  ),
                                if (!folder.startsWith('content://') &&
                                    onRelocateLocalFolder != null)
                                  LocalFolderRelocationButton(
                                    key: ValueKey(
                                      'relocate-local-folder-$folder',
                                    ),
                                    folder: folder,
                                    enabled: !localFilesBusy,
                                    relocate: onRelocateLocalFolder!,
                                    pickFolder: relocationFolderPicker,
                                  ),
                                IconButton(
                                  tooltip: '移除文件夹',
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 18,
                                  ),
                                  onPressed: localFilesBusy
                                      ? null
                                      : () => libraryController
                                            .removeLocalFolder(folder),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  if (libraryController.isRelocatingLocalFolder)
                    Padding(
                      padding: const EdgeInsets.only(left: 40, top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const LinearProgressIndicator(),
                          const SizedBox(height: 8),
                          Text(libraryController.scanStatus ?? '正在核对新位置…'),
                          if (libraryController.canCancelLocalFolderRelocation)
                            TextButton(
                              key: const ValueKey(
                                'cancel-local-folder-relocation',
                              ),
                              onPressed: libraryController.cancelScan,
                              child: const Text('取消重新定位'),
                            ),
                        ],
                      ),
                    ),
                  if (devices.isNotEmpty ||
                      playbackCoordinator.audioDeviceError != null ||
                      playbackCoordinator.audioDevicesError != null ||
                      playbackCoordinator.isRefreshingAudioDevices ||
                      playbackCoordinator.isUpdatingAudioDevice) ...[
                    const SizedBox(height: 32),
                    const _SectionTitle('音频输出'),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Flexible(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 360),
                            child: DropdownButtonFormField<String>(
                              key: ValueKey(
                                'audio-device-${playbackCoordinator.selectedAudioDevice}-${playbackCoordinator.isUpdatingAudioDevice}',
                              ),
                              isExpanded: true,
                              initialValue:
                                  devices.any(
                                    (d) =>
                                        d.id ==
                                        playbackCoordinator.selectedAudioDevice,
                                  )
                                  ? playbackCoordinator.selectedAudioDevice
                                  : playbackCoordinator
                                            .selectedAudioDevice
                                            .isEmpty &&
                                        devices.any(
                                          (device) => device.id == 'auto',
                                        )
                                  ? 'auto'
                                  : null,
                              hint: Text(
                                devices.isEmpty
                                    ? '没有可用的输出设备'
                                    : '当前设备已不可用，请重新选择',
                                overflow: TextOverflow.ellipsis,
                              ),
                              decoration: const InputDecoration(
                                labelText: '输出设备',
                              ),
                              items: [
                                for (final device in devices)
                                  DropdownMenuItem(
                                    value: device.id,
                                    child: Text(
                                      device.label,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged:
                                  devices.isEmpty ||
                                      playbackCoordinator
                                          .isRefreshingAudioDevices ||
                                      playbackCoordinator.isUpdatingAudioDevice
                                  ? null
                                  : (value) {
                                      if (value != null) {
                                        unawaited(
                                          playbackCoordinator
                                              .setAudioDevice(value)
                                              .catchError((Object _) {}),
                                        );
                                      }
                                    },
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          onPressed:
                              playbackCoordinator.isUpdatingAudioDevice ||
                                  playbackCoordinator.isRefreshingAudioDevices
                              ? null
                              : playbackCoordinator.refreshAudioDevices,
                          tooltip: '刷新音频设备',
                          icon: playbackCoordinator.isRefreshingAudioDevices
                              ? const SizedBox.square(
                                  dimension: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.refresh),
                        ),
                      ],
                    ),
                    if (playbackCoordinator.isUpdatingAudioDevice) ...[
                      const SizedBox(height: 12),
                      const Row(
                        children: [
                          SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 8),
                          Text('正在切换输出设备…'),
                        ],
                      ),
                    ],
                    if (playbackCoordinator.audioDevicesError
                        case final error?) ...[
                      const SizedBox(height: 12),
                      Text(
                        error,
                        key: const ValueKey('audio-devices-error'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                      TextButton(
                        key: const ValueKey('audio-devices-retry'),
                        onPressed:
                            playbackCoordinator.isRefreshingAudioDevices ||
                                playbackCoordinator.isUpdatingAudioDevice
                            ? null
                            : playbackCoordinator.refreshAudioDevices,
                        child: const Text('重新获取设备列表'),
                      ),
                    ],
                    if (playbackCoordinator.audioDeviceError
                        case final error?) ...[
                      const SizedBox(height: 12),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.info_outline,
                            size: 20,
                            color: theme.colorScheme.error,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              error,
                              key: const ValueKey('audio-device-error'),
                            ),
                          ),
                        ],
                      ),
                      TextButton(
                        key: const ValueKey('audio-device-retry'),
                        onPressed:
                            playbackCoordinator.isUpdatingAudioDevice ||
                                playbackCoordinator.isRefreshingAudioDevices
                            ? null
                            : () => unawaited(
                                playbackCoordinator
                                    .retryAudioDevice()
                                    .catchError((Object _) {}),
                              ),
                        child: const Text('重试切换输出设备'),
                      ),
                    ],
                  ],
                  if (systemMediaHealth != null &&
                      systemMediaHealth.status != SystemMediaStatus.closed) ...[
                    const SizedBox(height: 24),
                    SystemMediaHealthPanel(
                      health: systemMediaHealth,
                      onReconnect: playbackCoordinator.reconnectSystemMedia,
                      onRepublish: playbackCoordinator.republishSystemMedia,
                    ),
                  ],
                  const SizedBox(height: 32),
                  OfflineStoragePanel(downloads: offlineDownloads),
                  if (offlineDirectory != null) ...[
                    const SizedBox(height: 24),
                    OfflineDirectoryPanel(
                      controller: offlineDirectory!,
                      enabled: !libraryController.isRelocatingLocalFolder,
                    ),
                  ],
                  if (androidOfflineDirectory != null) ...[
                    const SizedBox(height: 24),
                    AndroidOfflineDirectoryPanel(
                      controller: androidOfflineDirectory!,
                      applyThroughHost: applyAndroidOfflineStorage,
                    ),
                  ],
                  const SizedBox(height: 32),
                  CrossfadePanel(controller: crossfade),
                  const SizedBox(height: 32),
                  ReplayGainPanel(controller: replayGain),
                  const SizedBox(height: 32),
                  EqualizerPanel(controller: equalizer),
                  if (captureBackupArchive != null) ...[
                    const SizedBox(height: 32),
                    BackupExportPanel(captureArchive: captureBackupArchive!),
                  ],
                  if (pickBackupArchive != null && prepareRestore != null) ...[
                    const SizedBox(height: 24),
                    BackupImportPanel(
                      pickArchive: pickBackupArchive!,
                      prepareRestore: prepareRestore!,
                    ),
                  ],
                  const SizedBox(height: 32),
                  if (desktopShell != null) ...[
                    const _SectionTitle('桌面窗口'),
                    const SizedBox(height: 8),
                    DesktopShellPanel(controller: desktopShell!),
                    const SizedBox(height: 24),
                  ],
                  const _SectionTitle('外观'),
                  const SizedBox(height: 16),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 360),
                    child: DropdownButtonFormField<ThemeMode>(
                      key: ValueKey('theme-mode-${themeMode.name}'),
                      isExpanded: true,
                      initialValue: themeMode,
                      decoration: const InputDecoration(labelText: '界面主题'),
                      items: const [
                        DropdownMenuItem(
                          value: ThemeMode.system,
                          child: Text('跟随系统'),
                        ),
                        DropdownMenuItem(
                          value: ThemeMode.light,
                          child: Text('浅色'),
                        ),
                        DropdownMenuItem(
                          value: ThemeMode.dark,
                          child: Text('深色'),
                        ),
                      ],
                      onChanged: (mode) {
                        if (mode != null) onThemeModeChanged(mode);
                      },
                    ),
                  ),
                  const SizedBox(height: 32),
                  const _SectionTitle('播放快捷键'),
                  const SizedBox(height: 12),
                  const Text('空格：播放 / 暂停\nCtrl + ← / →：上一首 / 下一首'),
                  const SizedBox(height: 8),
                  Text('在搜索框等文本输入区域内不会触发。', style: theme.textTheme.bodySmall),
                  const SizedBox(height: 32),
                  const _SectionTitle('关于'),
                  const SizedBox(height: 16),
                  Text('听泊 · Tuneberth', style: theme.textTheme.titleMedium),
                  const SizedBox(height: 6),
                  Text(
                    '让网盘音乐与本地收藏相聚。支持 115 OpenAPI 与本地音乐库。',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static String _localFolderDisplayName(String folder) {
    final normalized = p.normalize(folder);
    if (p.equals(p.dirname(normalized), normalized)) return folder;
    final name = p.basename(normalized);
    return name.isEmpty ? folder : name;
  }

  Future<void> _openConnect115(BuildContext context) async {
    final connected = await showCloud115AuthDialog(
      context,
      authSession: authSession,
      onSaveAppId: (appId) async {
        authSession.setAppId(appId);
        await preferences?.setOpen115AppId(appId);
      },
    );
    if (connected) {
      unawaited(libraryController.syncCloud());
    }
  }

  Future<void> _pickCloudFolder(BuildContext context) async {
    final chosen = await showCloud115FolderPickerDialog(
      context,
      gateway: open115Gateway,
      initialCid: libraryController.cloudRootCid,
      initialName: libraryController.cloudRootName,
    );
    if (chosen == null) return;
    await libraryController.setCloudRoot(cid: chosen.cid, name: chosen.name);
    unawaited(libraryController.syncCloud());
  }

  Future<void> _pickLocalFolder(BuildContext context) async {
    final saf = safLibrary;
    if (saf != null) {
      try {
        final tree = await saf.pickTree();
        if (tree != null) {
          await libraryController.addLocalFolder(tree.uri.toString());
        }
      } on AndroidSafException catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('未能取得持久读取权限，请重新选择并允许访问音乐文件夹')),
          );
        }
      }
      return;
    }
    final selected = await FilePicker.pickDirectory(dialogTitle: '选择本地音乐文件夹');
    if (selected == null) return;
    final folderPath = selected.isScheme('file')
        ? selected.toFilePath()
        : selected.toString();
    if (folderPath.trim().isEmpty) return;
    await libraryController.addLocalFolder(folderPath);
  }

  Future<void> _reauthorizeLocalFolder(
    BuildContext context,
    String folder,
  ) async {
    try {
      final tree = await safLibrary?.pickTree(initialUri: Uri.parse(folder));
      if (tree == null) return;
      if (tree.uri.toString() != folder) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('请选择原文件夹；如需添加其他目录，请使用“添加文件夹”')),
          );
        }
        return;
      }
      await libraryController.syncLocal();
    } on AndroidSafException catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('目录仍无法读取，请确认已允许访问该文件夹')));
      }
    }
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: Theme.of(context).textTheme.titleMedium
          ?.copyWith(fontWeight: FontWeight.w600),
    );
  }
}
