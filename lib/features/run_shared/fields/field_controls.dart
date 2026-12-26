import 'package:material_ui/material_ui.dart';

import '../../../models/field_snapshot.dart';
import '../../../shared/formatters.dart';
import 'fields_wording.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/stat_tile.dart';
import 'field_charts.dart';

/// Which step is shown, with a slider through the logged ones, and its
/// errors.
class FieldStepCard extends StatelessWidget {
  const FieldStepCard({
    super.key,
    required this.field,
    required this.index,
    required this.hasTarget,
    required this.onChanged,
  });

  final FieldSummary field;
  final int index;
  final bool hasTarget;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final steps = field.steps;
    final step = steps[index];
    final last = steps.length - 1;
    String stat(String key, String Function(double) format) => switch (step.stats[key]) {
      final v? => format(v),
      null => '–',
    };

    return SectionCard(
      title: FieldsWording.of(context).step(step.step),
      trailing: Text(
        index == last ? 'Latest of ${steps.length}' : '${index + 1} of ${steps.length}',
        style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (steps.length > 1)
            FieldIndexSlider(
              index: index,
              count: steps.length,
              previous: 'Previous snapshot',
              next: 'Next snapshot',
              label: (i) => FieldsWording.of(context).step(steps[i].step),
              onChanged: onChanged,
            ),
          const SizedBox(height: 8),
          if (hasTarget)
            Row(
              children: [
                Expanded(
                  child: StatTile(
                    label: field.isRollout ? 'Relative L2, all frames' : 'Relative L2',
                    value: stat(FieldStatKeys.relL2, formatRelativeError),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: StatTile(label: 'RMSE', value: stat(FieldStatKeys.rmse, formatMetric)),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: StatTile(
                    label: 'Max error',
                    value: stat(FieldStatKeys.maxError, formatMetric),
                  ),
                ),
              ],
            )
          // A simulation has nothing to compare its fields with: no note.
          else if (FieldsWording.of(context).compares)
            Text(
              field.kind == FieldKind.layer
                  ? 'A layer inside the model: there is no ground truth to compare with.'
                  : 'No ground truth logged: showing the prediction only.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

/// A slider over [count] positions, with buttons for one back and forward.
class FieldIndexSlider extends StatelessWidget {
  const FieldIndexSlider({
    super.key,
    required this.index,
    required this.count,
    required this.previous,
    required this.next,
    required this.label,
    required this.onChanged,
    this.leading,
  });

  final int index;
  final int count;
  final String previous;
  final String next;
  final String Function(int index) label;
  final ValueChanged<int> onChanged;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final last = count - 1;
    return Row(
      children: [
        ?leading,
        IconButton(
          tooltip: previous,
          icon: const Icon(Icons.chevron_left),
          onPressed: index > 0 ? () => onChanged(index - 1) : null,
        ),
        Expanded(
          child: Slider(
            value: index.toDouble(),
            max: last.toDouble(),
            divisions: last,
            label: label(index),
            semanticFormatterCallback: (value) => label(value.round()),
            onChanged: (value) {
              if (value.round() != index) onChanged(value.round());
            },
          ),
        ),
        IconButton(
          tooltip: next,
          icon: const Icon(Icons.chevron_right),
          onPressed: index < last ? () => onChanged(index + 1) : null,
        ),
      ],
    );
  }
}

/// Play a rollout, or pick one of its frames.
class FieldFrameControls extends StatelessWidget {
  const FieldFrameControls({
    super.key,
    required this.snapshot,
    required this.frame,
    required this.playing,
    required this.onPlay,
    required this.onChanged,
  });

  final FieldSnapshot snapshot;
  final int frame;
  final bool playing;
  final VoidCallback onPlay;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final relL2 = snapshot.frameStats[FieldStatKeys.relL2]?[frame];
    return SectionCard(
      title: 'Rollout: t = ${formatFieldTime(snapshot.times[frame])}',
      trailing: Text(
        [
          'Frame ${frame + 1} of ${snapshot.frames}',
          if (relL2 != null) 'rel. L2 ${formatRelativeError(relL2)}',
        ].join(' · '),
        style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
      ),
      child: FieldIndexSlider(
        index: frame,
        count: snapshot.frames,
        previous: 'Previous frame',
        next: 'Next frame',
        label: (i) => 't = ${formatFieldTime(snapshot.times[i])}',
        onChanged: onChanged,
        leading: IconButton.filledTonal(
          tooltip: playing ? 'Pause' : 'Play the rollout',
          icon: Icon(playing ? Icons.pause : Icons.play_arrow),
          onPressed: onPlay,
        ),
      ),
    );
  }
}

/// 3D fields: the 3D view, or slices.
class VolumeViewToggle extends StatelessWidget {
  const VolumeViewToggle({super.key, required this.sliced, required this.onChanged});

  final bool sliced;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => Center(
    child: SegmentedButton<bool>(
      segments: const [
        ButtonSegment(value: false, icon: Icon(Icons.view_in_ar_outlined), label: Text('3D view')),
        ButtonSegment(value: true, icon: Icon(Icons.layers_outlined), label: Text('Slices')),
      ],
      selected: {sliced},
      onSelectionChanged: (selection) => onChanged(selection.single),
    ),
  );
}

/// Which axis a 3D field is cut across, and where.
class FieldSliceControls extends StatelessWidget {
  const FieldSliceControls({
    super.key,
    required this.shape,
    required this.axis,
    required this.index,
    required this.onAxis,
    required this.onIndex,
  });

  final List<int> shape;
  final int axis;
  final int index;
  final ValueChanged<int> onAxis;
  final ValueChanged<int> onIndex;

  @override
  Widget build(BuildContext context) => SectionCard(
    title: '3D field: a slice across axis $axis',
    trailing: Text('${index + 1} of ${shape[axis]}'),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<int>(
          segments: [
            for (var a = 0; a < 3; a++)
              ButtonSegment(value: a, label: Text('Axis $a (${shape[a]})')),
          ],
          selected: {axis},
          showSelectedIcon: false,
          onSelectionChanged: (selection) => onAxis(selection.single),
        ),
        const SizedBox(height: 8),
        FieldIndexSlider(
          index: index,
          count: shape[axis],
          previous: 'Previous slice',
          next: 'Next slice',
          label: (i) => 'Slice ${i + 1}',
          onChanged: onIndex,
        ),
      ],
    ),
  );
}
