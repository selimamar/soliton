import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../data/providers.dart';
import '../../../shared/formatters.dart';
import 'fields_wording.dart';
import '../../../shared/widgets/xy_chart_card.dart';
import '../../../models/run_insights.dart';

/// Every curve the run logs (`run.log_curve`), at its latest step: e.g. the
/// error against resolution, or against a PDE parameter, with the range
/// seen in training shaded.
class CurvesCards extends ConsumerWidget {
  const CurvesCards({super.key, required this.runId, this.stepLabel});

  final String runId;

  /// When each curve was logged, e.g. "t = 6.4"; default as the
  /// [FieldsWording] above says ("step 1,200").
  final String Function(int step)? stepLabel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final curves = ref.watch(curvesProvider(runId)).value ?? const [];
    final shown = [
      for (final c in curves)
        if (c.steps.isNotEmpty) c,
    ];
    if (shown.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, curve) in shown.indexed) ...[
          if (i > 0) const SizedBox(height: 12),
          _curveCard(
            curve,
            stepLabel ?? (step) => FieldsWording.of(context).step(step, lower: true),
          ),
        ],
      ],
    );
  }

  static Widget _curveCard(LoggedSeries<CurveStep> curve, String Function(int) stepLabel) {
    final latest = curve.steps.last;
    bool spansDecades(List<double> v) {
      final positive = [
        for (final x in v)
          if (x.isFinite && x > 0) x,
      ];
      return positive.length == v.where((x) => x.isFinite).length &&
          positive.length > 1 &&
          positive.reduce(math.max) / positive.reduce(math.min) >= 10;
    }

    final relative = latest.yLabel.toLowerCase().contains('relative');
    final train = latest.trainRange;
    return XYChartCard(
      title: '${curve.name[0].toUpperCase()}${curve.name.substring(1)}',
      subtitle: stepLabel(latest.step),
      xLabel: latest.xLabel,
      logX: spansDecades(latest.x),
      logY: spansDecades(latest.y),
      band: train,
      bandLabel: train == null
          ? null
          : train.$1 == train.$2
          ? 'Dashed: trained at ${formatCoordinate(train.$1)}'
          : 'Shaded: seen in training',
      formatY: relative ? formatRelativeError : formatMetric,
      formatYTick: relative ? formatRelativeError : null,
      series: [
        XYSeries(
          label: latest.yLabel.isEmpty ? curve.name : latest.yLabel,
          color: ChartColors.validation,
          points: [for (final (i, x) in latest.x.indexed) (x, latest.y[i])],
        ),
      ],
    );
  }
}
