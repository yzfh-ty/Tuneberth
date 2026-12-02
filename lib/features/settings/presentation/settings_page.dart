import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../core/auth/auth_session.dart';
import '../../../core/network/open115_config.dart';
import '../../../core/network/open115_gateway.dart';
import '../../../core/storage/app_preferences.dart';
import '../../library/presentation/library_controller.dart';
import '../../playback/presentation/playback_coordinator.dart';
import 'cloud115_auth_dialog.dart';
import 'cloud115_folder_dialog.dart';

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
  });

  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final AuthSession authSession;
  final Open115Gateway open115Gateway;
  final LibraryController libraryController;
  final PlaybackCoordinator playbackCoordinator;
  final AppPreferences? preferences;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: Listenable.merge([
        authSession,
        libraryController,
        playbackCoordinator,
      ]),
      builder: (context, _) {
        final isConnected = authSession.isConnected;
        final user = authSession.user;
        final cloudSubtitle = switch (authSession.status) {
          AuthStatus.restoring => '正在恢复 115 会话…',
          AuthStatus.authorizing => '正在等待 115 授权…',
          AuthStatus.connected =>
            '已连接：${user?.userName.isNotEmpty == true ? user!.userName : user?.userId ?? '115 用户'} · 同步目录：${libraryController.cloudRootName}',
          AuthStatus.error => authSession.errorMessage ?? '115 连接异常，请重试或重新授权',
          AuthStatus.disconnected => '尚未连接账号',
        };

        final folders = libraryController.localFolders;
        final devices = playbackCoordinator.audioDevices;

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
                    trailing: Wrap(
                      spacing: 8,
                      children: [
                        if (authSession.status == AuthStatus.error &&
                            authSession.hasCredentials)
                          OutlinedButton(
                            onPressed: authSession.restore,
                            child: const Text('重试恢复'),
                          ),
                        if (!isConnected)
                          OutlinedButton(
                            key: const ValueKey('connect-115-button'),
                            onPressed: () => _openConnect115(context),
                            child: const Text('连接账号'),
                          )
                        else ...[
                          OutlinedButton(
                            onPressed: libraryController.isScanningCloud
                                ? null
                                : () => _pickCloudFolder(context),
                            child: const Text('选择目录'),
                          ),
                          FilledButton(
                            onPressed: libraryController.isScanningCloud
                                ? null
                                : libraryController.syncCloud,
                            child: Text(
                              libraryController.isScanningCloud
                                  ? '同步中…'
                                  : '同步网盘',
                            ),
                          ),
                          TextButton(
                            onPressed: () => _disconnect115(context),
                            child: const Text('断开'),
                          ),
                        ],
                      ],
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
                    trailing: Wrap(
                      spacing: 8,
                      children: [
                        if (folders.isNotEmpty)
                          OutlinedButton(
                            onPressed: libraryController.isScanningLocal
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
                          onPressed: libraryController.isScanningLocal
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
                                  child: Text(
                                    folder,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: '移除文件夹',
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 18,
                                  ),
                                  onPressed: () => libraryController
                                      .removeLocalFolder(folder),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  if (devices.isNotEmpty) ...[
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
                                'audio-device-${playbackCoordinator.selectedAudioDevice}',
                              ),
                              isExpanded: true,
                              initialValue:
                                  devices.any(
                                    (d) =>
                                        d.id ==
                                        playbackCoordinator.selectedAudioDevice,
                                  )
                                  ? playbackCoordinator.selectedAudioDevice
                                  : devices.first.id,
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
                              onChanged: (value) {
                                if (value != null) {
                                  playbackCoordinator.setAudioDevice(value);
                                }
                              },
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          onPressed: playbackCoordinator.refreshAudioDevices,
                          tooltip: '刷新音频设备',
                          icon: const Icon(Icons.refresh),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 32),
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

  Future<void> _disconnect115(BuildContext context) async {
    await authSession.disconnect();
    await libraryController.clearCloudData();
  }

  Future<void> _pickLocalFolder(BuildContext context) async {
    final selected = await FilePicker.pickDirectory(dialogTitle: '选择本地音乐文件夹');
    if (selected == null) return;
    final folderPath = selected.isScheme('file')
        ? selected.toFilePath()
        : selected.toString();
    if (folderPath.trim().isEmpty) return;
    await libraryController.addLocalFolder(folderPath);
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
