import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../models/field_snapshot.dart';
import '../../../models/metric_series.dart';
import '../../../shared/formatters.dart';
import 'fields_wording.dart';
import '../../../shared/widgets/line_chart_card.dart';
import '../../../shared/widgets/xy_chart_card.dart';

/// A 1D field (one frame of a rollout) as lines: prediction and truth, and
/// their difference.
List<Widget> fieldLineCharts(
  FieldSnapshot snapshot, {
  required int frame,
  String prediction = 'Prediction',
}) {
  {
    MetricSeries series(String name, Float32List data) {
      final values = snapshot.plane(data, frame: frame).values;
      return MetricSeries(
        name: name,
        points: [for (var i = 0; i < values.length; i++) MetricPoint(i, values[i])],
      );
    }

    final when = snapshot.isRollout ? ' at t = ${formatFieldTime(snapshot.times[frame])}' : '';
    final domain = snapshot.domain;
    final xAxis = ChartXAxis.positions(
      domain.axes == null ? 'Point' : domain.axisName(0),
      coordinate: domain.extent == null
          ? null
          : (i) => domain.coordinate(0, i, snapshot.shape.single),
    );
    return [
      LineChartCard(
        title: '${snapshot.hasTarget ? 'Prediction and ground truth' : prediction}$when',
        xAxis: xAxis,
        showLatest: false,
        maxPoints: 512,
        height: 200,
        yRange: (min: snapshot.valueRange.min, max: snapshot.valueRange.max),
        lines: [
          ChartLine(
            label: prediction,
            color: ChartColors.train,
            series: series('prediction', snapshot.prediction),
          ),
          if (snapshot.target case final target?)
            ChartLine(
              label: 'Ground truth',
              color: ChartColors.validation,
              series: series('target', target),
            ),
        ],
      ),
      if (snapshot.error case final error?)
        LineChartCard(
          title: 'Error (prediction − truth)$when',
          xAxis: xAxis,
          showLatest: false,
          maxPoints: 512,
          yRange: (min: -snapshot.maxAbsError, max: snapshot.maxAbsError),
          lines: [
            ChartLine(label: 'Error', color: ChartColors.gradient, series: series('error', error)),
          ],
        ),
    ];
  }
}

/// A frame's time: "0.3", "12", "1.5e-4".
String formatFieldTime(double t) {
  if (!t.isFinite) return formatMetric(t);
  if (t == t.roundToDouble() && t.abs() < 1e6) return t.toInt().toString();
  if (t.abs() < 1e-3 || t.abs() >= 1e4) return t.toStringAsExponential(2);
  // At most 3 decimals, without trailing zeros: 0.30000000000000004 -> "0.3".
  var text = t.toStringAsFixed(3);
  while (text.endsWith('0')) {
    text = text.substring(0, text.length - 1);
  }
  return text.endsWith('.') ? text.substring(0, text.length - 1) : text;
}

/// The relative L2 error of each frame of a rollout: how error builds up.
class RolloutErrorChart extends StatelessWidget {
  const RolloutErrorChart({
    super.key,
    required this.snapshot,
    required this.errors,
    required this.frame,
  });

  final FieldSnapshot snapshot;
  final List<double> errors;
  final int frame;

  @override
  Widget build(BuildContext context) => LineChartCard(
    title: 'Error along the rollout (step ${formatInt(snapshot.step)})',
    formatValue: formatRelativeError,
    xAxis: const ChartXAxis.positions('Frame'),
    showLatest: false,
    lines: [
      ChartLine(
        label: 'Relative L2',
        color: ChartColors.validation,
        series: MetricSeries(
          name: '${snapshot.name}/frameRelL2',
          points: [for (final (i, e) in errors.indexed) MetricPoint(i, e)],
        ),
      ),
    ],
  );
}

/// The relative L2 error at every logged step.
class ErrorOverTrainingChart extends StatelessWidget {
  const ErrorOverTrainingChart({super.key, required this.field});

  final FieldSummary field;

  @override
  Widget build(BuildContext context) => LineChartCard(
    title: 'Relative L2 error over training',
    logScale: true,
    formatValue: formatRelativeError,
    lines: [
      ChartLine(
        label: 'Relative L2',
        color: ChartColors.validation,
        series: MetricSeries(
          name: '${field.name}/relL2',
          points: [
            for (final s in field.steps)
              if (s.relL2 case final v?) MetricPoint(s.step, v),
          ],
        ),
      ),
    ],
  );
}

// Diagnostics: spectrum, physics, the validation set, curves ---------------------

/// The energy spectrum of the prediction and the truth, log-log: missing
/// energy at high wavenumbers is a neural operator's typical failure.
class FieldSpectrumCard extends StatelessWidget {
  const FieldSpectrumCard({super.key, required this.snapshot, required this.spectrum});

  final FieldSnapshot snapshot;
  final FieldSpectrum spectrum;

  @override
  Widget build(BuildContext context) => XYChartCard(
    title: 'Energy spectrum',
    subtitle: [
      FieldsWording.of(context).step(snapshot.step, lower: true),
      if (snapshot.isRollout) 'last frame, t = ${formatFieldTime(snapshot.times.last)}',
      'on the full grid',
    ].join(' · '),
    xLabel: 'Wavenumber |k|',
    logX: true,
    logY: true,
    series: [
      XYSeries(
        label: FieldsWording.of(context).prediction,
        color: ChartColors.train,
        points: [for (final (i, k) in spectrum.k.indexed) (k, spectrum.prediction[i])],
      ),
      if (spectrum.target case final target?)
        XYSeries(
          label: 'Ground truth',
          color: ChartColors.validation,
          points: [for (final (i, k) in spectrum.k.indexed) (k, target[i])],
        ),
    ],
  );
}

/// What a rollout should conserve, frame by frame, for the prediction and
/// the truth: its mean (mass), mean square (energy) and minimum.
class FieldPhysicsCard extends StatefulWidget {
  const FieldPhysicsCard({super.key, required this.snapshot});

  final FieldSnapshot snapshot;

  @override
  State<FieldPhysicsCard> createState() => _PhysicsCardState();
}

class _PhysicsCardState extends State<FieldPhysicsCard> {
  var _quantity = FieldStatKeys.mean;

  static const _quantities = {
    FieldStatKeys.mean: ('Mean', FieldStatKeys.targetMean),
    FieldStatKeys.meanSquare: ('Mean square', FieldStatKeys.targetMeanSquare),
    FieldStatKeys.min: ('Minimum', FieldStatKeys.targetMin),
  };

  @override
  Widget build(BuildContext context) {
    final stats = widget.snapshot.frameStats;
    final available = [
      for (final key in _quantities.keys)
        if (stats[key] != null) key,
    ];
    if (available.isEmpty) return const SizedBox.shrink();
    final key = available.contains(_quantity) ? _quantity : available.first;
    final (label, targetKey) = _quantities[key]!;
    final times = widget.snapshot.times;
    List<(double, double)> along(List<double> values) => [
      for (final (i, v) in values.indexed) (times[i], v),
    ];
    return XYChartCard(
      title: 'Physics along the rollout',
      subtitle: 'What should be conserved stays flat; the truth shows what to expect.',
      xLabel: 'Time',
      controls: SegmentedButton<String>(
        segments: [
          for (final k in available) ButtonSegment(value: k, label: Text(_quantities[k]!.$1)),
        ],
        selected: {key},
        showSelectedIcon: false,
        onSelectionChanged: (s) => setState(() => _quantity = s.single),
      ),
      series: [
        XYSeries(
          label: '$label, ${FieldsWording.of(context).prediction.toLowerCase()}',
          color: ChartColors.train,
          points: along(stats[key]!),
        ),
        if (stats[targetKey] case final target?)
          XYSeries(label: '$label, truth', color: ChartColors.validation, points: along(target)),
      ],
    );
  }
}
