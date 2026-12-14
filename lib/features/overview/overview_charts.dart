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
      hairline = scheme.outlineVariant;

  final Color finished;
  final Color live;
  final Color crashed;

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
