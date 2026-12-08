import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';

import '../data/audio_file_arguments.dart';

/// One window-wide target above the navigator, including player sheets. It
/// delegates synchronously to the existing graph-aware file-open admission.
class DesktopAudioDropTarget extends StatefulWidget {
  const DesktopAudioDropTarget({
    super.key,
    required this.child,
    required this.enabled,
    required this.onOpen,
    required this.onNotice,
  });

  final Widget child;
  final bool enabled;
  final Future<void> Function(List<String>) onOpen;
  final ValueChanged<String> onNotice;

  @override
  State<DesktopAudioDropTarget> createState() => _DesktopAudioDropTargetState();
}

class _DesktopAudioDropTargetState extends State<DesktopAudioDropTarget> {
  bool _hovering = false;

  @override
  void didUpdateWidget(covariant DesktopAudioDropTarget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _hovering = false;
  }

  void _hover(bool value) {
    if (mounted && _hovering != value) setState(() => _hovering = value);
  }

  void _drop(DropDoneDetails details) {
    _hover(false);
    if (!widget.enabled) return;
    final List<String> selected;
    try {
      if (details.files.length > 256) {
        throw const FormatException('Too many dropped files');
      }
      selected = AudioFileArguments.parseDrop([
        for (final item in details.files)
          if (item is! DropItemDirectory) item.path,
      ]);
    } on FormatException {
      widget.onNotice('一次最多拖入 256 个文件，请分批打开。');
      return;
    }
    if (selected.isEmpty) {
      widget.onNotice('请拖入本地音频文件；添加文件夹请使用“音乐来源”。');
      return;
    }
    // onOpen reserves the current graph before any asynchronous wait. The
    // accepted operation drains with that graph if restore starts immediately.
    unawaited(_open(selected));
  }

  Future<void> _open(List<String> paths) async {
    try {
      await widget.onOpen(paths);
    } catch (_) {
      if (mounted && widget.enabled) {
        widget.onNotice('暂时无法打开拖入的音频，请稍后重试。');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows && !Platform.isLinux) return widget.child;
    final colors = Theme.of(context).colorScheme;
    return DropTarget(
      key: const ValueKey('desktop-audio-drop-target'),
      enable: widget.enabled,
      onDragEntered: (_) => _hover(true),
      onDragExited: (_) => _hover(false),
      onDragDone: _drop,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_hovering && widget.enabled)
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color: colors.scrim.withValues(alpha: 0.55),
                  child: Center(
                    child: SingleChildScrollView(
                      child: Semantics(
                        liveRegion: true,
                        child: Card(
                          key: const ValueKey('desktop-audio-drop-hint'),
                          margin: const EdgeInsets.all(24),
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.audio_file_outlined,
                                  size: 40,
                                  color: colors.primary,
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  '松开以打开音频',
                                  textAlign: TextAlign.center,
                                  style: Theme.of(context).textTheme.titleLarge,
                                ),
                                const SizedBox(height: 8),
                                const Text(
                                  '将所选文件加入曲库并播放\n也可使用“打开音频文件”或 Ctrl+O',
                                  textAlign: TextAlign.center,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
