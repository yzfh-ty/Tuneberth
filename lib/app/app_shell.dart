import 'package:flutter/material.dart';

import '../core/auth/auth_session.dart';
import '../features/library/presentation/favorites_page.dart';
import '../features/library/presentation/library_page.dart';
import '../features/library/presentation/playlists_page.dart';
import '../features/playback/presentation/player_bar.dart';
import '../features/settings/presentation/settings_page.dart';
import 'app_dependencies.dart';
import 'app_theme.dart';

enum AppSection {
  library('音乐库', Icons.library_music_outlined),
  favorites('收藏', Icons.favorite_border),
  playlists('歌单', Icons.queue_music_outlined),
  settings('设置', Icons.settings_outlined);

  const AppSection(this.label, this.icon);

  final String label;
  final IconData icon;
}

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.themeMode,
    required this.onThemeModeChanged,
    required this.dependencies,
  });

  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final AppDependencies dependencies;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  AppSection _section = AppSection.library;

  void _navigate(AppSection section) => setState(() => _section = section);

  void _toggleTheme() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    widget.onThemeModeChanged(dark ? ThemeMode.light : ThemeMode.dark);
  }

  @override
  Widget build(BuildContext context) {
    final deps = widget.dependencies;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < AppTheme.compactBreakpoint;

        return Scaffold(
          body: SafeArea(
            bottom: false,
            child: Row(
              children: [
                if (!compact)
                  _Sidebar(
                    selected: _section,
                    authSession: deps.authSession,
                    onNavigate: _navigate,
                    onToggleTheme: _toggleTheme,
                  ),
                Expanded(
                  child: Column(
                    children: [
                      _Header(
                        section: _section,
                        compact: compact,
                        onToggleTheme: _toggleTheme,
                        onSources: () => _navigate(AppSection.settings),
                      ),
                      Expanded(child: _content(compact)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          bottomNavigationBar: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              PlayerBar(
                compact: compact,
                coordinator: deps.playbackCoordinator,
                libraryController: deps.libraryController,
              ),
              if (compact)
                NavigationBar(
                  selectedIndex: _section.index,
                  onDestinationSelected: (index) {
                    _navigate(AppSection.values[index]);
                  },
                  destinations: [
                    for (final section in AppSection.values)
                      NavigationDestination(
                        key: ValueKey('navigation-${section.name}'),
                        icon: Icon(section.icon),
                        label: section.label,
                      ),
                  ],
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _content(bool compact) {
    final deps = widget.dependencies;
    return switch (_section) {
      AppSection.library => LibraryPage(
        libraryController: deps.libraryController,
        playbackCoordinator: deps.playbackCoordinator,
        onManageSources: () => _navigate(AppSection.settings),
        compact: compact,
      ),
      AppSection.favorites => FavoritesPage(
        libraryController: deps.libraryController,
        playbackCoordinator: deps.playbackCoordinator,
        onBrowseLibrary: () => _navigate(AppSection.library),
        compact: compact,
      ),
      AppSection.playlists => PlaylistsPage(
        libraryController: deps.libraryController,
        playbackCoordinator: deps.playbackCoordinator,
        onBrowseLibrary: () => _navigate(AppSection.library),
        compact: compact,
      ),
      AppSection.settings => SettingsPage(
        themeMode: widget.themeMode,
        onThemeModeChanged: widget.onThemeModeChanged,
        authSession: deps.authSession,
        open115Gateway: deps.open115Gateway,
        libraryController: deps.libraryController,
        playbackCoordinator: deps.playbackCoordinator,
        preferences: deps.preferences,
      ),
    };
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.section,
    required this.compact,
    required this.onToggleTheme,
    required this.onSources,
  });

  final AppSection section;
  final bool compact;
  final VoidCallback onToggleTheme;
  final VoidCallback onSources;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        compact ? 20 : 32,
        20,
        compact ? 12 : 32,
        16,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              section.label,
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          if (section == AppSection.library)
            TextButton.icon(
              key: const ValueKey('manage-sources'),
              onPressed: onSources,
              icon: const Icon(Icons.add, size: 20),
              label: const Text('音乐来源'),
            ),
          if (compact)
            IconButton(
              key: const ValueKey('theme-toggle'),
              onPressed: onToggleTheme,
              tooltip: '切换深浅主题',
              icon: const Icon(Icons.brightness_6_outlined),
            ),
        ],
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.selected,
    required this.authSession,
    required this.onNavigate,
    required this.onToggleTheme,
  });

  final AppSection selected;
  final AuthSession authSession;
  final ValueChanged<AppSection> onNavigate;
  final VoidCallback onToggleTheme;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: SizedBox(
        width: 212,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Image.asset(
                    'assets/images/app_icon.png',
                    width: 36,
                    height: 36,
                    excludeFromSemantics: true,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '听泊 · Tuneberth',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 32),
              Padding(
                padding: const EdgeInsets.only(left: 12, bottom: 12),
                child: Text(
                  '我的音乐',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              for (final section in AppSection.values)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Material(
                    color: selected == section
                        ? theme.colorScheme.surfaceContainerHighest
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
                    child: InkWell(
                      key: ValueKey('navigation-${section.name}'),
                      onTap: () => onNavigate(section),
                      borderRadius: BorderRadius.circular(
                        AppTheme.cornerRadius,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 14,
                        ),
                        child: Row(
                          children: [
                            Icon(section.icon, size: 22),
                            const SizedBox(width: 12),
                            Text(section.label),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              const Spacer(),
              AnimatedBuilder(
                animation: authSession,
                builder: (context, _) {
                  final statusLabel = switch (authSession.status) {
                    AuthStatus.connected =>
                      authSession.user?.userName.isNotEmpty == true
                          ? '115 · ${authSession.user!.userName}'
                          : '已连接 115',
                    AuthStatus.restoring => '正在恢复 115…',
                    AuthStatus.authorizing => '等待 115 授权…',
                    AuthStatus.error => '115 连接异常',
                    AuthStatus.disconnected => '未连接 115',
                  };
                  return Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => onNavigate(AppSection.settings),
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 6,
                            ),
                            child: Text(
                              statusLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('theme-toggle'),
                        onPressed: onToggleTheme,
                        tooltip: '切换深浅主题',
                        icon: const Icon(Icons.brightness_6_outlined),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
