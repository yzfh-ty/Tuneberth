import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'playback_coordinator.dart';

/// Local desktop controls. Editable fields retain all their normal key events.
class PlaybackShortcuts extends StatelessWidget {
  const PlaybackShortcuts({
    super.key,
    required this.playback,
    required this.child,
  });
  final PlaybackCoordinator playback;
  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    onKeyEvent: (node, event) {
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      final focused = FocusManager.instance.primaryFocus?.context;
      if (focused?.widget is EditableText ||
          focused?.findAncestorWidgetOfExactType<EditableText>() != null) {
        return KeyEventResult.ignored;
      }
      final keyboard = HardwareKeyboard.instance;
      if (keyboard.isAltPressed ||
          keyboard.isMetaPressed ||
          keyboard.isShiftPressed) {
        return KeyEventResult.ignored;
      }
      final key = event.logicalKey;
      if (keyboard.isControlPressed) {
        if (key == LogicalKeyboardKey.arrowRight && playback.canGoNext) {
          playback.next();
        } else if (key == LogicalKeyboardKey.arrowLeft &&
            playback.canGoPrevious) {
          playback.previous();
        } else {
          return KeyEventResult.ignored;
        }
      } else if (key == LogicalKeyboardKey.space && playback.hasTrack) {
        // Space on a focused button belongs to that button.
        if (focused?.findAncestorWidgetOfExactType<ButtonStyleButton>() !=
            null) {
          return KeyEventResult.ignored;
        }
        playback.togglePlayPause();
      } else {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    },
    child: child,
  );
}
