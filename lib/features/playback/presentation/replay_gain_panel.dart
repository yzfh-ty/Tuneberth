import 'dart:async';

import 'package:flutter/material.dart';

import '../domain/replay_gain_settings.dart';
import 'replay_gain_controller.dart';

/// Uses the same device settings and confirmation pattern as the equalizer.
class ReplayGainPanel extends StatefulWidget {
  const ReplayGainPanel({super.key, this.controller});

  final ReplayGainController? controller;

  @override
  State<ReplayGainPanel> createState() => _ReplayGainPanelState();
}

class _ReplayGainPanelState extends State<ReplayGainPanel> {
  late ReplayGainSettings _draft;

  @override
  void initState() {
    super.initState();
    _draft = widget.controller?.settings ?? ReplayGainSettings();
    widget.controller?.addListener(_controllerChanged);
  }

  @override
  void didUpdateWidget(covariant ReplayGainPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.controller, oldWidget.controller)) return;
    oldWidget.controller?.removeListener(_controllerChanged);
    _draft = widget.controller?.settings ?? ReplayGainSettings();
    widget.controller?.addListener(_controllerChanged);
  }

  void _controllerChanged() {
    setState(() {
      if (widget.controller?.busy != true) {
        _draft = widget.controller?.settings ?? ReplayGainSettings();
      }
    });
  }

  void _submit(ReplayGainSettings settings) {
    setState(() => _draft = settings);
    final controller = widget.controller;
    if (controller != null) unawaited(controller.update(settings));
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_controllerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final controller = widget.controller;
    final supported = controller?.supported ?? false;
    final busy = controller?.busy ?? false;
    final canEdit = supported && !busy;
    final enabled = _draft.mode != ReplayGainMode.off;
    final error = supported ? controller?.errorMessage : null;
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Column(
      key: const ValueKey('replaygain-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '响度均衡',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (busy) ...[
              const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Text('应用中…', style: theme.textTheme.bodySmall),
            ],
          ],
        ),
        const SizedBox(height: 8),
        Text(
          supported
              ? '使用音频自带的 ReplayGain 标签调整音量，不会分析或改写文件。无标签时默认不调整。'
              : '当前播放引擎不支持 ReplayGain 响度均衡',
          key: const ValueKey('replaygain-description'),
          style: secondary,
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<ReplayGainMode>(
          key: ValueKey('replaygain-mode-${_draft.mode.name}'),
          initialValue: _draft.mode,
          isExpanded: true,
          decoration: const InputDecoration(labelText: '响度模式'),
          items: const [
            DropdownMenuItem(value: ReplayGainMode.off, child: Text('关闭')),
            DropdownMenuItem(value: ReplayGainMode.track, child: Text('按曲目')),
            DropdownMenuItem(value: ReplayGainMode.album, child: Text('按专辑')),
          ],
          onChanged: canEdit
              ? (mode) {
                  if (mode != null) _submit(_draft.copyWith(mode: mode));
                }
              : null,
        ),
        if (error != null) ...[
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
                child: Text(error, key: const ValueKey('replaygain-error')),
              ),
            ],
          ),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                key: const ValueKey('replaygain-retry'),
                onPressed: canEdit
                    ? () => unawaited(controller!.retry())
                    : null,
                child: const Text('重试'),
              ),
              TextButton(
                key: const ValueKey('replaygain-disable-after-error'),
                onPressed: canEdit
                    ? () => _submit(_draft.copyWith(mode: ReplayGainMode.off))
                    : null,
                child: const Text('关闭响度均衡'),
              ),
            ],
          ),
        ],
        if (enabled) ...[
          const SizedBox(height: 8),
          SwitchListTile(
            key: const ValueKey('replaygain-prevent-clipping'),
            contentPadding: EdgeInsets.zero,
            title: const Text('根据峰值标签防削波'),
            subtitle: const Text('限制响度补偿带来的增益，建议保持开启。'),
            value: _draft.preventClipping,
            onChanged: canEdit
                ? (value) => _submit(_draft.copyWith(preventClipping: value))
                : null,
          ),
          ExpansionTile(
            key: const ValueKey('replaygain-advanced'),
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 8),
            title: const Text('高级调整'),
            children: [
              _GainSlider(
                label: '标签前级',
                value: _draft.preampDb,
                min: -12,
                max: 12,
                sliderKey: const ValueKey('replaygain-preamp'),
                onChanged: canEdit
                    ? (value) => setState(() {
                        _draft = _draft.copyWith(preampDb: value);
                      })
                    : null,
                onChangeEnd: canEdit ? (_) => _submit(_draft) : null,
              ),
              _GainSlider(
                label: '无标签调整',
                value: _draft.fallbackDb,
                min: -12,
                max: 0,
                sliderKey: const ValueKey('replaygain-fallback'),
                onChanged: canEdit
                    ? (value) => setState(() {
                        _draft = _draft.copyWith(fallbackDb: value);
                      })
                    : null,
                onChangeEnd: canEdit ? (_) => _submit(_draft) : null,
              ),
              Text('没有响度标签的音频只能保持原音量或衰减；关闭响度均衡时不应用以上调整。', style: secondary),
            ],
          ),
        ],
      ],
    );
  }
}

class _GainSlider extends StatelessWidget {
  const _GainSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.sliderKey,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final ValueKey<String> sliderKey;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final amount =
        '${value > 0 ? '+' : ''}${value.toStringAsFixed(value == value.roundToDouble() ? 0 : 1)} dB';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label)),
            Text(amount, key: ValueKey('${sliderKey.value}-value')),
          ],
        ),
        Slider(
          key: sliderKey,
          min: min,
          max: max,
          divisions: (max - min).round(),
          value: value,
          label: amount,
          semanticFormatterCallback: (number) => '${number.round()} 分贝',
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        ),
      ],
    );
  }
}
