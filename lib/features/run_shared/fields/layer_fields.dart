import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../data/providers.dart';
import '../../../models/field_snapshot.dart';
import '../../../shared/colormaps.dart';
import '../../../shared/formatters.dart';
import '../../../shared/widgets/section_card.dart';
import 'volume_card.dart';
import 'field_heatmap.dart';
import 'field_controls.dart';
import 'field_maps.dart';

// Inside the model ---------------------------------------------------------------

/// The step of [layer] to show next to output step [step]: the latest one
/// at or before it, else its first.
int layerStep(FieldSummary layer, int step) {
  var chosen = layer.steps.first.step;
  for (final s in layer.steps) {
    if (s.step <= step) chosen = s.step;
  }
  return chosen;
}

/// A filmstrip of what each layer outputs, input to output, for the step
/// shown (or the nearest one before it); tap one to see it large.
class LayerFieldsCard extends StatelessWidget {
  const LayerFieldsCard({
    super.key,
    required this.runId,
    required this.layers,
    required this.atStep,
    required this.selected,
    required this.onSelected,
    this.title = 'Inside the model',
    this.description =
        'What each layer outputs for one sample, in order through the network. '
        'Channels are averaged; each map has its own colour scale.',
    this.arrows = true,
  });

  final String title;
  final String description;

  /// Arrows between the tiles: they follow each other through the network.
  final bool arrows;
  final String runId;
  final List<FieldSummary> layers;
  final int atStep;
  final String? selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final steps = {for (final l in layers) layerStep(l, atStep)};
    final open = layers.where((l) => l.name == selected).firstOrNull;
    return SectionCard(
      title: title,
      trailing: Text(
        steps.length == 1 ? 'Step ${formatInt(steps.single)}' : 'Nearest steps',
        style: muted,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(description, style: muted),
          const SizedBox(height: 12),
          SizedBox(
            height: 176,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: layers.length,
              separatorBuilder: (_, _) => arrows
                  ? const Padding(
                      padding: EdgeInsets.only(top: 50),
                      child: Icon(Icons.arrow_forward, size: 16),
                    )
                  : const SizedBox(width: 8),
              itemBuilder: (context, i) => _LayerTile(
                runId: runId,
                layer: layers[i],
                step: layerStep(layers[i], atStep),
                selected: layers[i].name == selected,
                onTap: () => onSelected(layers[i].name),
              ),
            ),
          ),
          if (open != null) ...[
            const SizedBox(height: 12),
            _LayerDetail(runId: runId, layer: open, step: layerStep(open, atStep)),
          ],
        ],
      ),
    );
  }
}

class _LayerTile extends ConsumerWidget {
  const _LayerTile({
    required this.runId,
    required this.layer,
    required this.step,
    required this.selected,
    required this.onTap,
  });

  final String runId;
  final FieldSummary layer;
  final int step;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final value = ref.watch(fieldSnapshotProvider((runId: runId, name: layer.name, step: step)));
    final snapshot = value.value;
    return SizedBox(
      width: 120,
      child: Material(
        color: selected ? theme.colorScheme.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  layer.label,
                  style: theme.textTheme.labelLarge,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 6),
                SizedBox(
                  height: 108,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: switch (snapshot) {
                          final s? => Center(
                            child: _LayerMap(snapshot: s, plane: tilePlane(s, s.prediction)),
                          ),
                          null when value.hasError => const Center(
                            child: Icon(Icons.error_outline),
                          ),
                          null => const Center(child: CircularProgressIndicator(strokeWidth: 2)),
                        },
                      ),
                      // A 3D output: the tile is a slice; tapping opens it in 3D.
                      if (layer.shape.length == 3)
                        Positioned(
                          right: 2,
                          top: 2,
                          child: Tooltip(
                            message: '3D output: tap to see it in 3D',
                            child: Container(
                              padding: const EdgeInsets.all(2),
                              decoration: BoxDecoration(
                                color: theme.colorScheme.surface.withValues(alpha: 0.85),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Icon(Icons.view_in_ar_outlined, size: 14),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  snapshot?.reduction ?? '',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LayerMap extends StatelessWidget {
  const _LayerMap({required this.snapshot, required this.plane, this.onSelect, this.selected});

  final FieldSnapshot snapshot;
  final FieldPlane plane;
  final ValueChanged<GridPoint>? onSelect;
  final GridPoint? selected;

  @override
  Widget build(BuildContext context) {
    final range = snapshot.valueRange;
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: FieldHeatmap(
        data: plane.values,
        rows: plane.rows,
        columns: plane.columns,
        low: range.min,
        high: range.max,
        colormap: Colormap.viridis,
        aspectRatio: plane.rows == 1 ? 6 : null,
        onSelect: onSelect,
        selected: selected,
        semanticLabel:
            'Output of layer ${snapshot.layer ?? snapshot.name}, ${snapshot.reduction ?? ''}, '
            'values ${formatMetric(range.min)} to ${formatMetric(range.max)}',
      ),
    );
  }
}

class _LayerDetail extends ConsumerStatefulWidget {
  const _LayerDetail({required this.runId, required this.layer, required this.step});

  final String runId;
  final FieldSummary layer;
  final int step;

  @override
  ConsumerState<_LayerDetail> createState() => _LayerDetailState();
}

class _LayerDetailState extends ConsumerState<_LayerDetail> {
  GridPoint? _point;

  /// 3D layers: slices instead of the 3D view, and which slice (null: the
  /// middle, across the shortest axis).
  bool _sliced = false;
  int? _axis;
  int? _slice;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final snapshot = ref
        .watch(
          fieldSnapshotProvider((runId: widget.runId, name: widget.layer.name, step: widget.step)),
        )
        .value;
    if (snapshot == null) return const SizedBox(height: 40);
    final is3D = snapshot.dimensions == 3;
    final axis = is3D ? (_axis ?? shortestAxis(snapshot.shape)) : 0;
    final slice = is3D
        ? (_slice ?? snapshot.shape[axis] ~/ 2).clamp(0, snapshot.shape[axis] - 1)
        : 0;
    final plane = snapshot.plane(snapshot.prediction, axis: axis, index: slice);
    final range = snapshot.valueRange;
    final point = switch (_point) {
      final p? => (
        row: p.row.clamp(0, plane.rows - 1),
        column: p.column.clamp(0, plane.columns - 1),
      ),
      null => null,
    };
    final caption = Text(
      [
        if (snapshot.layerShape case final s?)
          snapshot.kind == FieldKind.weights
              ? 'weights ${s.join(' × ')}'
              : 'output ${s.join(' × ')} per sample',
        ?snapshot.reduction,
        if (is3D) '3D: ${snapshot.shape.join(' × ')}',
      ].join(' · '),
      style: muted,
    );

    if (is3D && !_sliced) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.layer.label, style: theme.textTheme.titleSmall),
          const SizedBox(height: 2),
          caption,
          const SizedBox(height: 8),
          VolumeViewToggle(sliced: false, onChanged: (v) => setState(() => _sliced = v)),
          const SizedBox(height: 8),
          VolumeCard(
            // A new layer starts from the default view.
            key: ValueKey(widget.layer.name),
            snapshot: snapshot,
            frame: 0,
            playing: false,
            loading: false,
            framed: false,
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(widget.layer.label, style: theme.textTheme.titleSmall),
        const SizedBox(height: 2),
        caption,
        const SizedBox(height: 8),
        if (is3D) ...[
          VolumeViewToggle(sliced: true, onChanged: (v) => setState(() => _sliced = v)),
          const SizedBox(height: 8),
          SegmentedButton<int>(
            segments: [
              for (var a = 0; a < 3; a++)
                ButtonSegment(value: a, label: Text('Axis $a (${snapshot.shape[a]})')),
            ],
            selected: {axis},
            showSelectedIcon: false,
            onSelectionChanged: (selection) => setState(() {
              _axis = selection.single;
              _slice = null;
              _point = null;
            }),
          ),
          FieldIndexSlider(
            index: slice,
            count: snapshot.shape[axis],
            previous: 'Previous slice',
            next: 'Next slice',
            label: (i) => 'Slice ${i + 1}',
            onChanged: (i) => setState(() => _slice = i),
          ),
          Text('Slice ${slice + 1} of ${snapshot.shape[axis]} across axis $axis', style: muted),
          const SizedBox(height: 8),
        ],
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _LayerMap(
                  snapshot: snapshot,
                  plane: plane,
                  selected: point,
                  onSelect: (p) => setState(() => _point = p),
                ),
                const SizedBox(height: 6),
                ColorBar(colormap: Colormap.viridis, low: range.min, high: range.max),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          point == null
              ? 'Tap the map to read a value.'
              : 'Row ${point.row}, column ${point.column} · '
                    '${formatMetric(plane.values[point.row * plane.columns + point.column])}',
          style: muted,
        ),
      ],
    );
  }
}
