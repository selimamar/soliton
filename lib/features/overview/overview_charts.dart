import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../models/run.dart';
import '../../shared/formatters.dart';
import 'overview_data.dart';

/// The fill of a day with [count] runs started, of [most] on the busiest
/// day: one hue (the theme's accent), lighter for fewer.
Color activityColor(ColorScheme scheme, int count, int most) {
  if (count <= 0 || most <= 0) return scheme.surfaceContainerHighest;
  final level = (count / most * 4).ceil().clamp(1, 4);
  return scheme.primary.withValues(alpha: const [0.25, 0.45, 0.7, 1.0][level - 1]);
}

/// "Fewer ▢▢▢▢▢ more", the key to the calendar's shades.
class ActivityLegend extends StatelessWidget {
  const ActivityLegend({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final style = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    Widget box(int level) => Container(
      width: 10,
      height: 10,
      margin: const EdgeInsets.symmetric(horizontal: 1),
      decoration: BoxDecoration(
        color: activityColor(scheme, level, 4),
        borderRadius: BorderRadius.circular(2),
      ),
    );
    return ExcludeSemantics(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('Fewer', style: style),
          const SizedBox(width: 4),
          for (var level = 0; level <= 4; level++) box(level),
          const SizedBox(width: 4),
          Text('more', style: style),
        ],
      ),
    );
  }
}

/// The colours of the Projects boards.
class ProjectColors {
  ProjectColors(ColorScheme scheme)
    : finished = scheme.outline,
      live = RunStatus.live.color(scheme),
      crashed = scheme.error,
      progress = scheme.primary,
      best = scheme.onSurface,
      hairline = scheme.outlineVariant;

  final Color finished;
  final Color live;
  final Color crashed;

  /// The best-so-far line.
  final Color progress;

  /// The dot on the best run.
  final Color best;
  final Color hairline;

  /// The fill for runs in [status]'s part of a compute bar.
  Color of(RunStatus status) => switch (status) {
    RunStatus.live => live,
    RunStatus.crashed => crashed,
    _ => finished,
  };
}

/// The parts of a compute bar, in the order they're drawn.
const computeParts = [RunStatus.finished, RunStatus.live, RunStatus.crashed];

/// Compute hours (see [computeHoursOf]): "12 compute-h", "3.5 compute-h",
/// "<0.1 compute-h".
String formatHours(double hours) {
  const unit = 'compute-h';
  if (hours <= 0) return '0 $unit';
  if (hours < 0.1) return '<0.1 $unit';
  if (hours < 10) return '${hours.toStringAsFixed(1)} $unit';
  return '${formatInt(hours.round())} $unit';
}

Widget _legendItem(TextStyle? style, String label, Widget mark) => Row(
  mainAxisSize: MainAxisSize.min,
  children: [
    mark,
    const SizedBox(width: 4),
    Text(label, style: style),
  ],
);

/// The key to the compute bars: finished, live and crashed.
class ComputeLegend extends StatelessWidget {
  const ComputeLegend({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = ProjectColors(theme.colorScheme);
    final style = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    Widget box(Color c) => Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(2)),
    );
    return ExcludeSemantics(
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        children: [
          _legendItem(style, 'Finished', box(colors.finished)),
          _legendItem(style, 'Live', box(colors.live)),
          _legendItem(style, 'Crashed', box(colors.crashed)),
        ],
      ),
    );
  }
}

/// The key to the progress charts: the best so far, the compute spent since
/// it last improved, and the best run.
class ProgressLegend extends StatelessWidget {
  const ProgressLegend({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = ProjectColors(theme.colorScheme);
    final style = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return ExcludeSemantics(
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        children: [
          _legendItem(
            style,
            'Best so far',
            Container(width: 16, height: 2, color: colors.progress),
          ),
          _legendItem(
            style,
            'No gain since',
            CustomPaint(size: const Size(16, 2), painter: _DottedPainter(colors.progress)),
          ),
          _legendItem(
            style,
            'Best run',
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(color: colors.best, shape: BoxShape.circle),
            ),
          ),
        ],
      ),
    );
  }
}

class _DottedPainter extends CustomPainter {
  _DottedPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) =>
      _dotted(canvas, Offset(0, size.height / 2), size.width, Paint()..color = color);

  @override
  bool shouldRepaint(_DottedPainter old) => old.color != color;
}

/// Dots 2 px long every 5 px along [width] from [start].
void _dotted(Canvas canvas, Offset start, double width, Paint paint) {
  paint
    ..strokeWidth = 2
    ..strokeCap = StrokeCap.round;
  for (var x = 0.0; x < width; x += 5) {
    canvas.drawLine(start + Offset(x, 0), start + Offset(math.min(x + 2, width), 0), paint);
  }
}

/// A project's compute hours as one bar, split by its runs' state, as long as
/// [project]'s share of [most] (the project with the most).
class ComputeBar extends StatelessWidget {
  const ComputeBar({super.key, required this.project, required this.most});

  final ProjectOverview project;
  final double most;

  static const height = 10.0;
  static const gap = 2.0;

  @override
  Widget build(BuildContext context) {
    final colors = ProjectColors(Theme.of(context).colorScheme);
    final parts = [
      for (final status in computeParts)
        if ((project.computeHours[status] ?? 0) > 0) (status, project.computeHours[status]!),
    ];
    return ExcludeSemantics(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final room = constraints.maxWidth - gap * (parts.length - 1);
          final children = <Widget>[];
          for (final (i, (status, hours)) in parts.indexed) {
            if (i > 0) children.add(const SizedBox(width: gap));
            children.add(
              Container(
                key: ValueKey(status),
                width: math.max(2, room * hours / math.max(most, 1e-9)),
                height: height,
                decoration: BoxDecoration(
                  color: colors.of(status),
                  borderRadius: BorderRadius.horizontal(
                    left: Radius.circular(i == 0 ? 2 : 0),
                    right: Radius.circular(i == parts.length - 1 ? 4 : 0),
                  ),
                ),
              ),
            );
          }
          return SizedBox(
            height: height,
            child: Row(children: children),
          );
        },
      ),
    );
  }
}

/// Where a [ProgressChart] puts things: x is the compute spent (0 to the
/// project's total), y the best so far (lower is better, so further down;
/// on a log scale when every value is positive).
class ProgressLayout {
  ProgressLayout(this.project, this.width) {
    final total = math.max(project.compute, 1e-9);
    final values = [for (final s in project.progress) s.value];
    if (values.isEmpty) return;
    final log = values.every((v) => v > 0);
    double scale(double v) => log ? math.log(v) : v;
    final hi = scale(values.reduce(math.max));
    final lo = scale(values.reduce(math.min));
    const pad = 5.0;
    for (final s in project.progress) {
      steps.add(
        Offset(
          pad + (width - 2 * pad) * (s.compute / total).clamp(0, 1),
          hi == lo ? height / 2 : pad + (height - 2 * pad - 4) * (hi - scale(s.value)) / (hi - lo),
        ),
      );
    }
  }

  static const height = 44.0;

  final ProjectOverview project;
  final double width;

  /// Where each new best fell, in order.
  final steps = <Offset>[];
}

/// A project's best result against the compute it took: each step down is
/// a run that beat every one started before it, at the compute of all the
/// runs up to it. A dotted tail is the compute of the runs since, with no
/// gain.
class ProgressChart extends StatelessWidget {
  const ProgressChart({super.key, required this.project});

  final ProjectOverview project;

  @override
  Widget build(BuildContext context) {
    final colors = ProjectColors(Theme.of(context).colorScheme);
    return ExcludeSemantics(
      child: LayoutBuilder(
        builder: (context, constraints) => CustomPaint(
          size: Size(constraints.maxWidth, ProgressLayout.height),
          painter: _ProgressPainter(ProgressLayout(project, constraints.maxWidth), colors),
        ),
      ),
    );
  }
}

class _ProgressPainter extends CustomPainter {
  _ProgressPainter(this.layout, this.colors);

  final ProgressLayout layout;
  final ProjectColors colors;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawLine(
      Offset(0, size.height - 0.5),
      Offset(size.width, size.height - 0.5),
      Paint()..color = colors.hairline,
    );
    final steps = layout.steps;
    if (steps.isEmpty) return;
    // Faint, from nothing spent to the first result: the compute it took.
    if (steps.first.dx > 6) {
      canvas.drawLine(
        Offset(0, steps.first.dy),
        steps.first,
        Paint()
          ..color = colors.progress.withValues(alpha: 0.3)
          ..strokeWidth = 2,
      );
    }
    var level = steps.first.dy;
    final path = Path()..moveTo(steps.first.dx, level);
    for (final step in steps.skip(1)) {
      path.lineTo(step.dx, level); // Along at the old best...
      level = step.dy;
      path.lineTo(step.dx, level); // ...then down to the new one.
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = colors.progress
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round,
    );
    final last = steps.last;
    final end = size.width - 5;
    if (end - last.dx > 4) {
      _dotted(
        canvas,
        last + const Offset(6, 0),
        end - last.dx - 6,
        Paint()..color = colors.progress,
      );
    }
    final dot = Paint()..color = colors.progress;
    for (final step in steps.take(steps.length - 1)) {
      canvas.drawCircle(step, 3, dot);
    }
    canvas.drawCircle(last, 4.5, Paint()..color = colors.best);
  }

  @override
  bool shouldRepaint(_ProgressPainter old) =>
      old.layout.project != layout.project ||
      old.layout.width != layout.width ||
      old.colors.progress != colors.progress ||
      old.colors.best != colors.best;
}
