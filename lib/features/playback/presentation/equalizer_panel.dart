import 'dart:async';

import 'package:flutter/material.dart';

import '../domain/equalizer_settings.dart';
import 'equalizer_controller.dart';

/// A compact equalizer editor. Dragging is local until the thumb is released.
class EqualizerPanel extends StatefulWidget {
  const EqualizerPanel({super.key, this.controller});

  final EqualizerController? controller;

  @override
  State<EqualizerPanel> createState() => _EqualizerPanelState();
}

class _EqualizerPanelState extends State<EqualizerPanel> {
  late EqualizerSettings _draft;

  @override
  void initState() {
    super.initState();
    _draft = widget.controller?.settings ?? EqualizerSettings();
    widget.controller?.addListener(_controllerChanged);
  }

  @override
  void didUpdateWidget(covariant EqualizerPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller?.removeListener(_controllerChanged);
    _draft = widget.controller?.settings ?? EqualizerSettings();
    widget.controller?.addListener(_controllerChanged);
  }

  void _controllerChanged() {
    setState(() {
      // Keep the released thumb in place while the native mutation is pending.
      // A rejected mutation returns to the last curve confirmed by the engine.
      if (widget.controller?.busy != true) {
        _draft = widget.controller?.settings ?? EqualizerSettings();
      }
    });
  }

  @override
  void dispose() {
    widget.controller?.removeListener(_controllerChanged);
    super.dispose();
  }

  void _submit(EqualizerSettings value) {
    setState(() => _draft = value);
    final controller = widget.controller;
    if (controller != null) unawaited(controller.update(value));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final controller = widget.controller;
    final supported = controller?.supported ?? false;
    final busy = controller?.busy ?? false;
    final canToggle = supported && !busy;
    final canEdit = canToggle && _draft.enabled;
    final presetId = _draft.preset?.id ?? 'custom';
    final automaticHeadroom = _draft.preampDb - _draft.effectivePreampDb;
    final error = supported ? controller?.errorMessage : null;

    return Column(
      key: const ValueKey('equalizer-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '均衡器',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (busy) ...[
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Text('应用中…', style: theme.textTheme.bodySmall),
              const SizedBox(width: 8),
            ],
            Semantics(
              label: '启用均衡器',
              child: Switch(
                key: const ValueKey('equalizer-enabled'),
                value: _draft.enabled,
                onChanged: canToggle
                    ? (value) => _submit(_draft.copyWith(enabled: value))
                    : null,
              ),
            ),
          ],
        ),
        if (!supported)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              '当前播放引擎不支持均衡器',
              key: const ValueKey('equalizer-unsupported'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          )
        else if (!_draft.enabled && error == null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              '开启后可调节音色，设置会保存在本机。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.info_outline, size: 20, color: colors.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        error,
                        key: const ValueKey('equalizer-error'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      key: const ValueKey('equalizer-retry'),
                      onPressed: busy
                          ? null
                          : () => unawaited(controller!.retry()),
                      child: const Text('重试'),
                    ),
                    TextButton.icon(
                      key: const ValueKey('equalizer-disable-after-error'),
                      onPressed: canToggle
                          ? () => _submit(_draft.copyWith(enabled: false))
                          : null,
                      icon: const Icon(Icons.volume_off_outlined, size: 18),
                      label: const Text('关闭音效'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<String>(
                key: ValueKey('equalizer-preset-$presetId'),
                initialValue: presetId,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '音效预设'),
                items: [
                  for (final preset in EqualizerPreset.values)
                    DropdownMenuItem(
                      value: preset.id,
                      child: Text(preset.label),
                    ),
                  const DropdownMenuItem(
                    value: 'custom',
                    enabled: false,
                    child: Text('自定义'),
                  ),
                ],
                onChanged: canEdit
                    ? (value) {
                        if (value == null || value == 'custom') return;
                        final preset = EqualizerPreset.values.firstWhere(
                          (preset) => preset.id == value,
                        );
                        _submit(_draft.applyPreset(preset));
                      }
                    : null,
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              key: const ValueKey('equalizer-reset'),
              onPressed: canEdit ? () => _submit(_draft.reset()) : null,
              child: const Text('重置'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (
          var index = 0;
          index < EqualizerSettings.frequenciesHz.length;
          index++
        )
          _GainRow(
            label: EqualizerSettings.frequencyLabels[index],
            sliderKey: ValueKey('equalizer-band-$index'),
            valueKey: ValueKey('equalizer-band-value-$index'),
            value: _draft.gains[index],
            onChanged: canEdit
                ? (value) => setState(() {
                    _draft = _draft.withBand(index, value);
                  })
                : null,
            onChangeEnd: canEdit ? (_) => _submit(_draft) : null,
          ),
        const SizedBox(height: 12),
        _GainRow(
          label: '前级',
          sliderKey: const ValueKey('equalizer-preamp'),
          valueKey: const ValueKey('equalizer-preamp-value'),
          value: _draft.preampDb,
          min: -12,
          max: 0,
          onChanged: canEdit
              ? (value) => setState(() {
                  _draft = _draft.copyWith(preampDb: value);
                })
              : null,
          onChangeEnd: canEdit ? (_) => _submit(_draft) : null,
        ),
        const SizedBox(height: 8),
        Text(
          '自动预留 ${_number(automaticHeadroom)} dB 余量 · '
          '前级合计 ${_decibels(_draft.effectivePreampDb)}',
          key: const ValueKey('equalizer-headroom'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '逐段提升会累加预留，降低失真风险，音量可能变小。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _GainRow extends StatelessWidget {
  const _GainRow({
    required this.label,
    required this.sliderKey,
    required this.valueKey,
    required this.value,
    required this.onChanged,
    required this.onChangeEnd,
    this.min = -12,
    this.max = 12,
  });

  final String label;
  final Key sliderKey;
  final Key valueKey;
  final double value;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final double min;
  final double max;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      height: 44,
      child: Row(
        children: [
          SizedBox(
            width: 54,
            child: Text(label, style: theme.textTheme.bodySmall),
          ),
          Expanded(
            child: Semantics(
              label: '$label增益',
              child: Slider(
                key: sliderKey,
                value: value,
                min: min,
                max: max,
                divisions: ((max - min) * 2).round(),
                label: _decibels(value),
                semanticFormatterCallback: _decibels,
                onChanged: onChanged,
                onChangeEnd: onChangeEnd,
              ),
            ),
          ),
          SizedBox(
            width: 62,
            child: Text(
              _decibels(value),
              key: valueKey,
              textAlign: TextAlign.end,
              style: theme.textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}

String _number(double value) => value == value.roundToDouble()
    ? value.toStringAsFixed(0)
    : value.toStringAsFixed(1);

String _decibels(double value) => '${value > 0 ? '+' : ''}${_number(value)} dB';
