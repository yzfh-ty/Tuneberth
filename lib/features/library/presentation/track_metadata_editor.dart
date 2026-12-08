import 'package:flutter/material.dart';

import '../domain/music_track.dart';
import '../domain/track_metadata_override.dart';
import 'library_controller.dart';

/// Captures the source and existing edit before opening the form. Saving uses
/// that exact observation, so a changed source or another edit cannot be lost.
Future<bool> showTrackMetadataEditor(
  BuildContext context, {
  required LibraryController library,
  required MusicTrack track,
}) async {
  if (!context.mounted || !library.canEditMetadata(track)) return false;
  final source = library.sourceTrackForId(track.id);
  if (source == null) return false;
  final previous = library.metadataOverrides[source.id];
  final saved = await showDialog<bool>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (_) => _TrackMetadataEditor(
      library: library,
      source: source,
      previous: previous,
    ),
  );
  if (saved == true && context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('歌曲信息已保存。')));
  }
  return saved == true;
}

class _TrackMetadataEditor extends StatefulWidget {
  const _TrackMetadataEditor({
    required this.library,
    required this.source,
    required this.previous,
  });

  final LibraryController library;
  final MusicTrack source;
  final TrackMetadataOverride? previous;

  @override
  State<_TrackMetadataEditor> createState() => _TrackMetadataEditorState();
}

class _TrackMetadataEditorState extends State<_TrackMetadataEditor> {
  final _form = GlobalKey<FormState>();
  final _touched = <String>{};
  late final Map<String, TextEditingController> _fields;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final track = widget.previous?.apply(widget.source) ?? widget.source;
    _fields = {
      'title': TextEditingController(text: track.title),
      'artist': TextEditingController(text: track.artist),
      'album': TextEditingController(text: track.album),
      'albumArtist': TextEditingController(text: track.albumArtist),
      'genre': TextEditingController(text: track.genre),
      'year': TextEditingController(text: _numberText(track.year)),
      'trackNumber': TextEditingController(
        text: _numberText(track.trackNumber),
      ),
      'discNumber': TextEditingController(text: _numberText(track.discNumber)),
    };
  }

  static String _numberText(int value) => value == 0 ? '' : '$value';

  @override
  void dispose() {
    for (final controller in _fields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  String? _text(String key, String? previous) =>
      _touched.contains(key) ? _fields[key]!.text : previous;

  int? _number(String key, int? previous) {
    if (!_touched.contains(key)) return previous;
    final text = _fields[key]!.text.trim();
    return text.isEmpty ? 0 : int.parse(text);
  }

  TrackMetadataOverride _edited() {
    final previous = widget.previous?.matches(widget.source) == true
        ? widget.previous
        : null;
    return TrackMetadataOverride(
      sha1: widget.source.sha1.toLowerCase(),
      byteSize: widget.source.fileSize,
      title: _text('title', previous?.title),
      artist: _text('artist', previous?.artist),
      album: _text('album', previous?.album),
      albumArtist: _text('albumArtist', previous?.albumArtist),
      genre: _text('genre', previous?.genre),
      year: _number('year', previous?.year),
      trackNumber: _number('trackNumber', previous?.trackNumber),
      discNumber: _number('discNumber', previous?.discNumber),
    );
  }

  void _submit() {
    if (_saving || !_form.currentState!.validate()) return;
    if (widget.previous == null && _touched.isEmpty) {
      Navigator.of(context).pop(false);
      return;
    }
    final edited = _edited();
    _save(edited.isEmpty ? null : edited);
  }

  Future<void> _save(TrackMetadataOverride? value) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.library.saveMetadataOverride(
        widget.source,
        widget.previous,
        value,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '保存未完成，请稍后重试；若歌曲信息已发生变化，请关闭后重新打开。';
        });
      }
    }
  }

  Widget _field(String key, String label, {bool number = false}) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: TextFormField(
      key: ValueKey('metadata-$key'),
      controller: _fields[key],
      enabled: !_saving,
      autofocus: key == 'title',
      textInputAction: TextInputAction.next,
      keyboardType: number ? TextInputType.number : TextInputType.text,
      decoration: InputDecoration(
        labelText: label,
        errorStyle: TextStyle(
          color: Theme.of(context).colorScheme.onErrorContainer,
        ),
      ),
      onChanged: (_) => setState(() => _touched.add(key)),
      validator: (value) {
        if (!_touched.contains(key)) return null;
        final text = value ?? '';
        if (!number) {
          if (text.length > 4096) return '最多输入 4096 个字符。';
          if (text.contains('\u0000')) return '包含无效字符，请修改后重试。';
          return null;
        }
        final trimmed = text.trim();
        if (trimmed.isEmpty) return null;
        final parsed = int.tryParse(trimmed);
        if (parsed == null || parsed < 0 || parsed > 9999) {
          return '请输入 0–9999 的整数，或留空。';
        }
        return null;
      },
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      key: const ValueKey('track-metadata-editor'),
      scrollable: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      title: const Text('编辑歌曲信息'),
      content: SizedBox(
        width: 480,
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('仅修改听泊中的歌曲信息，不会改写音频文件。'),
              _field('title', '标题'),
              _field('artist', '艺术家'),
              _field('album', '专辑'),
              _field('albumArtist', '专辑艺术家'),
              _field('genre', '流派'),
              _field('year', '年份', number: true),
              _field('trackNumber', '音轨号', number: true),
              _field('discNumber', '碟号', number: true),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Semantics(
                    liveRegion: true,
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.errorContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('reset-track-metadata'),
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: _saving || (widget.previous == null && _touched.isEmpty)
              ? null
              : () => _save(null),
          child: const Text('恢复文件信息'),
        ),
        TextButton(
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('save-track-metadata'),
          style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: _saving ? null : _submit,
          child: Text(_saving ? '保存中…' : '保存'),
        ),
      ],
    ),
  );
}
