import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../data/providers.dart';
import '../../../models/field_snapshot.dart';
import '../../../shared/colormaps.dart';
import '../../../shared/formatters.dart';
import 'fields_wording.dart';
import '../../../shared/widgets/exportable.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/stat_tile.dart';
import '../../../models/run_insights.dart';
import 'volume_card.dart';
import 'field_heatmap.dart';
import 'field_maps.dart';
import 'field_charts.dart';
import 'layer_fields.dart';

/// The whole validation set at the step shown (or the nearest before it):
/// how the error is spread over samples, and the worst ones, to open.
class ValidationCard extends ConsumerWidget {
  const ValidationCard({
    super.key,
    required this.runId,
    required this.field,
    required this.atStep,
    required this.worstFields,
  });

  final String runId;
  final String field;
  final int atStep;
  final List<FieldSummary> worstFields;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final series = ref
        .watch(evalsProvider(runId))
        .value
        ?.where((e) => e.name == field && e.steps.isNotEmpty)
        .firstOrNull;
    if (series == null) return const SizedBox.shrink();
    final eval = series.atOrBefore(atStep, (s) => s.step);
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    String stat(String key) => switch (eval.stats[key]) {
      final v? => formatRelativeError(v),
      null => '–',
    };
    final nonFinite = eval.stats['nonFinite'] ?? 0;
    return Exportable(
      fileName: '$field validation set step ${eval.step}',
      builder: (context, exportButton) => SectionCard(
        title: 'Validation set',
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                '${formatInt(eval.count)} samples · step ${formatInt(eval.step)}',
                style: muted,
              ),
            ),
            exportButton,
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: StatTile(label: 'Median', value: stat('median')),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: StatTile(label: '90% under', value: stat('p90')),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: StatTile(label: 'Worst', value: stat('max')),
                ),
              ],
            ),
            if (nonFinite > 0) ...[
              const SizedBox(height: 6),
              Text(
                '${formatInt(nonFinite.round())} samples have no finite error (NaN or ∞).',
                style: muted?.copyWith(color: theme.colorScheme.error),
              ),
            ],
            if (eval.histogram case final histogram?) ...[
              const SizedBox(height: 12),
              _ErrorHistogramView(histogram: histogram),
            ],
            if (eval.worst.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Worst samples', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              SizedBox(
                height: 150,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: eval.worst.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (context, i) {
                    final worst = eval.worst[i];
                    final summary = worstFields
                        .where((f) => f.name == worst.fieldName(field))
                        .firstOrNull;
                    return _WorstTile(
                      runId: runId,
                      worst: worst,
                      name: worst.fieldName(field),
                      step: summary == null ? eval.step : layerStep(summary, eval.step),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// How many samples have each error (relative L2, log scale).
class _ErrorHistogramView extends StatelessWidget {
  const _ErrorHistogramView({required this.histogram});

  final ErrorHistogram histogram;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final counts = histogram.counts;
    final most = counts.fold(0, math.max);
    final total = counts.fold(0, (a, b) => a + b);
    return Semantics(
      label:
          'Error histogram: $total samples, from ${formatRelativeError(histogram.edges.first)} '
          'to ${formatRelativeError(histogram.edges.last)}',
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 72,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (final c in counts)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 0.5),
                        child: FractionallySizedBox(
                          heightFactor: most == 0 ? 0 : math.max(c / most, c > 0 ? 0.04 : 0),
                          alignment: Alignment.bottomCenter,
                          child: Container(
                            decoration: BoxDecoration(
                              color: ChartColors.validation.withValues(alpha: 0.75),
                              borderRadius: const BorderRadius.vertical(top: Radius.circular(2)),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Text(formatRelativeError(histogram.edges.first), style: muted),
                Expanded(
                  child: Text(
                    'relative L2 per sample (log scale)',
                    textAlign: TextAlign.center,
                    style: muted,
                  ),
                ),
                Text(formatRelativeError(histogram.edges.last), style: muted),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// One of the worst samples: its error map, rank, index and error. Tap to
/// see it in full.
class _WorstTile extends ConsumerWidget {
  const _WorstTile({
    required this.runId,
    required this.worst,
    required this.name,
    required this.step,
  });

  final String runId;
  final WorstSample worst;
  final String name;
  final int step;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final value = ref.watch(fieldSnapshotProvider((runId: runId, name: name, step: step)));
    final snapshot = value.value;
    return SizedBox(
      width: 112,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: snapshot == null
              ? null
              : () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  showDragHandle: true,
                  builder: (_) => _WorstSheet(snapshot: snapshot, worst: worst),
                ),
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 92,
                  child: switch (snapshot) {
                    final s? when s.error != null => Center(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: () {
                          final plane = tilePlane(s, s.error!);
                          return FieldHeatmap(
                            data: plane.values,
                            rows: plane.rows,
                            columns: plane.columns,
                            low: -s.maxAbsError,
                            high: s.maxAbsError,
                            colormap: Colormap.diverging,
                            aspectRatio: plane.rows == 1 ? 6 : null,
                            semanticLabel:
                                'Error map of sample ${worst.sample}, '
                                'relative L2 ${formatRelativeError(worst.relL2)}',
                          );
                        }(),
                      ),
                    ),
                    null when value.hasError => const Center(child: Icon(Icons.error_outline)),
                    _ => const Center(child: CircularProgressIndicator(strokeWidth: 2)),
                  },
                ),
                const SizedBox(height: 4),
                Text(
                  '#${worst.rank} · sample ${worst.sample}',
                  style: theme.textTheme.labelMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  formatRelativeError(worst.relL2),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A worst sample in full: prediction, truth and error, like the main view.
class _WorstSheet extends StatefulWidget {
  const _WorstSheet({required this.snapshot, required this.worst});

  final FieldSnapshot snapshot;
  final WorstSample worst;

  @override
  State<_WorstSheet> createState() => _WorstSheetState();
}

class _WorstSheetState extends State<_WorstSheet> {
  GridPoint? _point;

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    final title =
        'Sample ${widget.worst.sample} · #${widget.worst.rank} worst · '
        '${formatRelativeError(widget.worst.relL2)}';
    final List<Widget> views;
    if (s.dimensions == 1) {
      views = fieldLineCharts(s, frame: 0, prediction: FieldsWording.of(context).prediction);
    } else if (s.dimensions == 3) {
      views = [VolumeCard(snapshot: s, frame: 0, playing: false, loading: false)];
    } else {
      views = [
        FieldMapsCard(
          snapshot: s,
          title: title,
          planes: (data) => s.plane(data),
          subtitle: '',
          loading: false,
          point: _point,
          onSelect: (p) => setState(() => _point = p),
          describePoint: (p) => describeFieldPoint(s, {0: p.row, 1: p.column}),
          axesNote: fieldAxesNote(s, rowAxis: 0, columnAxis: 1),
        ),
      ];
    }
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      builder: (context, controller) => ListView(
        controller: controller,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        children: [
          if (s.dimensions != 2) ...[
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
          ],
          for (final v in views) ...[v, const SizedBox(height: 12)],
        ],
      ),
    );
  }
}
