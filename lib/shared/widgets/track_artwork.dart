import 'dart:io';

import 'package:flutter/material.dart';

import '../../app/app_theme.dart';
import '../../features/library/domain/music_track.dart';

class TrackArtwork extends StatelessWidget {
  const TrackArtwork({
    super.key,
    required this.track,
    this.size = 44,
    this.borderRadius = AppTheme.cornerRadius,
  });

  final MusicTrack? track;
  final double size;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final item = track;
    Widget? image;

    if (item != null && !item.needsRelink) {
      if (item.coverPath.isNotEmpty) {
        final file = File(item.coverPath);
        if (file.existsSync()) {
          image = Image.file(
            file,
            width: size,
            height: size,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => _placeholder(theme),
          );
        }
      } else if (item.artwork != null &&
          (item.artwork!.isScheme('http') || item.artwork!.isScheme('https'))) {
        image = Image.network(
          item.artwork.toString(),
          width: size,
          height: size,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => _placeholder(theme),
        );
      }
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: SizedBox(
        width: size,
        height: size,
        child: image ?? _placeholder(theme),
      ),
    );
  }

  Widget _placeholder(ThemeData theme) {
    return ColoredBox(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Center(
        child: Icon(
          Icons.music_note_outlined,
          size: (size * 0.45).clamp(18.0, 56.0),
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
