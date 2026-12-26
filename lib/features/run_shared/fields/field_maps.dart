import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../../models/field_snapshot.dart';
import '../../../shared/colormaps.dart';
import '../../../shared/formatters.dart';
import 'fields_wording.dart';
import '../../../shared/widgets/exportable.dart';
import '../../../shared/widgets/section_card.dart';
import 'field_heatmap.dart';

/// The first of the shortest axes.
int shortestAxis(List<int> shape) {
  var best = 0;
  for (var a = 1; a < shape.length; a++) {
    if (shape[a] < shape[best]) best = a;
  }
  return best;
}

/// A plane of [data] for a small tile: 1D as a strip, 2D as is, a 3D
/// field's middle slice across its shortest axis.
FieldPlane tilePlane(FieldSnapshot s, Float32List data) {
  if (s.dimensions != 3) return s.plane(data);
  final axis = shortestAxis(s.shape);
  return s.plane(data, axis: axis, index: s.shape[axis] ~/ 2);
}

/// The rows and columns of a 3D field's slice across [axis].
(int, int) fieldPlaneAxes(int axis) => switch (axis) {
  0 => (1, 2),
  1 => (0, 2),
  _ => (0, 1),
};

/// Where a grid point is: "y = 0.42, x = 1.57" in the run's domain, else
/// "Row 3, column 7" (2D) or "Point (1, 2, 3)" (3D). [indices]: axis ->
/// grid index.
String describeFieldPoint(FieldSnapshot s, Map<int, int> indices) {
  final axes = indices.keys.toList()..sort();
  if (s.domain.isEmpty) {
    if (axes.length == 2 && s.dimensions == 2) {
      return 'Row ${indices[0]}, column ${indices[1]}';
    }
    if (axes.length == 1) return 'point ${indices[axes.single]}';
    return 'Point (${[for (final a in axes) indices[a]].join(', ')})';
  }
  return [
    for (final a in axes)
      '${s.domain.axisName(a)} = '
          '${formatCoordinate(s.domain.coordinate(a, indices[a]!.toDouble(), s.shape[a]))}',
  ].join(', ');
}

/// Which way the axes run on a map, in the run's domain: "x 0 → 1 across,
/// y 0 → 1 down", or "0 → 1 across, 0 → 2 down" for axes logged without
/// names. Null without a domain.
String? fieldAxesNote(FieldSnapshot s, {int? rowAxis, required int columnAxis, String? rows}) {
  if (s.domain.isEmpty) return null;
  final named = s.domain.axes;
  String axis(int a) {
    final range = s.domain.extent?[a];
    final name = named != null && a < named.length ? named[a] : null;
    if (range == null) return s.domain.axisName(a);
    final span = '${formatCoordinate(range.$1)} → ${formatCoordinate(range.$2)}';
    return name == null ? span : '$name $span';
  }

  return [
    '${axis(columnAxis)} across',
    if (rowAxis != null) '${axis(rowAxis)} down' else if (rows != null) '$rows down',
  ].join(', ');
}

/// Prediction, ground truth and error side by side as heatmaps of the same
/// 2D cut ([planes]), with the values at a tapped point.
class FieldMapsCard extends StatelessWidget {
  const FieldMapsCard({
    super.key,
    required this.snapshot,
    required this.planes,
    required this.subtitle,
    required this.loading,
    required this.point,
    required this.onSelect,
    required this.describePoint,
    this.markedRow,
    this.aspectRatio,
    this.axesNote,
    this.title,
  });

  final FieldSnapshot snapshot;
  final FieldPlane Function(Float32List data) planes;

  /// Which way the domain's axes run on the maps (see [fieldAxesNote]).
  final String? axesNote;

  /// Default: the field's name.
  final String? title;
  final String subtitle;
  final bool loading;
  final GridPoint? point;
  final ValueChanged<GridPoint> onSelect;
  final String Function(GridPoint point) describePoint;

  /// A row to mark (the current frame of a space-time map).
  final int? markedRow;

  /// Width over height of the maps; default: square grid cells.
  final double? aspectRatio;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final range = snapshot.valueRange;
    final errorScale = snapshot.maxAbsError;
    final shape = snapshot.shape.join(' × ');
    final original = snapshot.originalShape.join(' × ');
    final prediction = planes(snapshot.prediction);
    final target = snapshot.target == null ? null : planes(snapshot.target!);
    final error = snapshot.error == null ? null : planes(snapshot.error!);
    final rows = prediction.rows, columns = prediction.columns;
    final picked = switch (point) {
      final p? => (row: p.row.clamp(0, rows - 1), column: p.column.clamp(0, columns - 1)),
      null => null,
    };

    Widget map(String label, FieldPlane plane, Colormap colormap, double low, double high) =>
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(label, style: theme.textTheme.labelLarge),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: FieldHeatmap(
                data: plane.values,
                rows: rows,
                columns: columns,
                low: low,
                high: high,
                colormap: colormap,
                selected: picked,
                onSelect: onSelect,
                markedRow: markedRow,
                aspectRatio: aspectRatio,
                semanticLabel:
                    '$label of ${snapshot.name} at step ${formatInt(snapshot.step)}, '
                    '$rows by $columns, values ${formatMetric(low)} to ${formatMetric(high)}',
              ),
            ),
            const SizedBox(height: 6),
            ColorBar(colormap: colormap, low: low, high: high),
          ],
        );

    final maps = [
      map(FieldsWording.of(context).prediction, prediction, Colormap.viridis, range.min, range.max),
      if (target != null) map('Ground truth', target, Colormap.viridis, range.min, range.max),
      if (error != null) map('Error', error, Colormap.diverging, -errorScale, errorScale),
    ];

    String readout(GridPoint p) {
      String value(FieldPlane plane) => formatMetric(plane.values[p.row * columns + p.column]);
      return [
        describePoint(p),
        'prediction ${value(prediction)}',
        if (target != null) 'truth ${value(target)}',
        if (error != null) 'error ${value(error)}',
      ].join(' · ');
    }

    return Exportable(
      fileName: '${title ?? snapshot.name} step ${snapshot.step}',
      builder: (context, exportButton) => SectionCard(
        title: title ?? snapshot.name,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(shape == original ? shape : '$shape (of $original)', style: muted),
            ),
            exportButton,
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (subtitle.isNotEmpty) ...[Text(subtitle, style: muted), const SizedBox(height: 10)],
            LayoutBuilder(
              builder: (context, constraints) {
                const gap = 12.0;
                final perRow = constraints.maxWidth >= 560
                    ? maps.length
                    : (maps.length == 1 ? 1 : 2);
                final width = (constraints.maxWidth - gap * (perRow - 1)) / perRow;
                return Wrap(
                  spacing: gap,
                  runSpacing: 16,
                  children: [for (final m in maps) SizedBox(width: width, child: m)],
                );
              },
            ),
            if (axesNote != null) ...[const SizedBox(height: 8), Text(axesNote!, style: muted)],
            const SizedBox(height: 12),
            SizedBox(height: 3, child: loading ? const LinearProgressIndicator() : null),
            const SizedBox(height: 6),
            Text(
              point == null ? 'Tap a map to read the values at a point.' : readout(picked!),
              style: muted,
            ),
          ],
        ),
      ),
    );
  }
}
