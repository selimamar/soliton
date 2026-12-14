import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../models/metric_series.dart';
import '../../models/run.dart';
import '../../models/run_cost.dart';
import '../../models/run_insights.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/exportable.dart';
import '../../shared/widgets/fold_open.dart';
import 'overview_charts.dart';
import 'overview_data.dart';

/// A week or a month in a few lines: how much ran, the best new result,
/// where the compute went and what crashes cost.
class Recap {
  const Recap({
    required this.from,
    required this.computeHours,
    required this.cost,
    required this.started,
    required this.crashed,
    required this.lostHours,
    this.lostCost,
    this.lostMostly,
    this.biggest,
    this.newBest,
  });

  /// From [from] to [until] (local midnights; [until] not included) as of
  /// [now]: the part of each run (training or simulation) inside it.
  /// [metrics]: each run's latest and lowest value of [progressMetrics], for
  /// the new best.
  factory Recap.of(
    List<Run> all, {
    required DateTime from,
    required DateTime until,
    required DateTime now,
    Map<String, Map<String, LatestMetric>> metrics = const {},
  }) {
    final to = now.isBefore(until) ? now : until;
    bool startedIn(Run r) => !r.startedAt.isBefore(from) && r.startedAt.isBefore(to);

    var compute = 0.0, lost = 0.0;
    double? cost, lostCost;
    Run? lostMostly;
    var lostMost = 0.0;
    final byProject = <String, double>{};
    var started = 0, crashed = 0;
    for (final r in all) {
      if (r.status == RunStatus.queued) continue;
      if (startedIn(r)) started++;
      if (!to.isAfter(from)) continue;
      final hours = overlap(r, from, to).inSeconds / 3600;
      if (hours <= 0) continue;
      final h = computeHoursOf(r, hours);
      final dollars = switch (HourlyPrice.of(r.system)) {
        final price? => price.dollars * hours,
        null => null,
      };
      compute += h;
      if (dollars != null) cost = (cost ?? 0) + dollars;
      byProject[r.project] = (byProject[r.project] ?? 0) + h;
      final crashedHere =
          r.status == RunStatus.crashed &&
          r.endedAt != null &&
          !r.endedAt!.isBefore(from) &&
          r.endedAt!.isBefore(to);
      if (crashedHere) {
        crashed++;
        lost += h;
        if (dollars != null) lostCost = (lostCost ?? 0) + dollars;
        if (h > lostMost) (lostMost, lostMostly) = (h, r);
      }
    }

    ({String project, double hours, double share})? biggest;
    for (final MapEntry(key: project, value: hours) in byProject.entries) {
      if (biggest == null || hours > biggest.hours) {
        biggest = (project: project, hours: hours, share: compute > 0 ? hours / compute : 0);
      }
    }

    // The project whose best result improved most in it, against its runs
    // started before.
    NewBest? newBest;
    final projects = {for (final r in all) r.project};
    for (final project in projects) {
      final runs = [
        for (final r in all)
          if (r.project == project && r.status != RunStatus.queued) r,
      ];
      final metric = progressMetrics
          .where((m) => runs.any((r) => _lowest(metrics[r.id]?[m]) != null))
          .firstOrNull;
      if (metric == null) continue;
      double? before;
      ({double value, Run run})? week;
      for (final r in runs) {
        final value = _lowest(metrics[r.id]?[metric]);
        if (value == null) continue;
        if (r.startedAt.isBefore(from)) {
          if (before == null || value < before) before = value;
        } else if (startedIn(r) && (week == null || value < week.value)) {
          week = (value: value, run: r);
        }
      }
      if (week == null || before == null || week.value >= before || before <= 0) continue;
      final gain = (before - week.value) / before;
      if (newBest == null || gain > newBest.gain) {
        newBest = NewBest(
          project: project,
          metric: metric,
          value: week.value,
          before: before,
          run: week.run,
        );
      }
    }

    return Recap(
      from: from,
      computeHours: compute,
      cost: cost,
      started: started,
      crashed: crashed,
      lostHours: lost,
      lostCost: lostCost,
      lostMostly: lostMostly,
      biggest: biggest,
      newBest: newBest,
    );
  }

  final DateTime from;

  /// Compute hours inside it (see [computeHoursOf]).
  final double computeHours;
  final double? cost;

  /// Runs started in it.
  final int started;

  /// Runs that crashed in it.
  final int crashed;

  /// The compute hours its crashed runs took in it, and what they cost.
  final double lostHours;
  final double? lostCost;

  /// The crashed run that took the most of them.
  final Run? lostMostly;

  /// The project that took the most compute hours, and its share.
  final ({String project, double hours, double share})? biggest;

  final NewBest? newBest;

  bool get isEmpty => computeHours <= 0 && started == 0;
}

/// A project's best result improved (see [Recap.newBest]).
class NewBest {
  const NewBest({
    required this.project,
    required this.metric,
    required this.value,
    required this.before,
    required this.run,
  });

  final String project;
  final String metric;
  final double value;

  /// Its best before.
  final double before;

  /// The run that reached [value].
  final Run run;

  /// How much lower than before, as a share (0.21: 21% better).
  double get gain => (before - value) / before;

  String get formatted =>
      metric == MetricKeys.relL2 ? formatRelativeError(value) : formatMetric(value);
}

double? _lowest(LatestMetric? m) {
  final value = m?.min ?? m?.latest;
  return value != null && value.isFinite ? value : null;
}

/// A [Recap] under the calendar: closed, one line ("Your week · 66
/// compute-h · ≈ $120"); tapped open, a big number for its compute hours,
/// then its best new result, biggest spender and what crashes cost. Open,
/// it can be shared as an image.
class RecapCard extends StatelessWidget {
  const RecapCard({
    super.key,
    required this.recap,
    required this.heading,
    required this.title,
    required this.onOpen,
  });

  final Recap recap;

  /// "Your week", "Your month".
  final String heading;

  /// "Dec 7 – 13, 2026", "December 2026".
  final String title;
  final void Function(Run run) onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final r = recap;
    final period = heading.replaceFirst('Your ', '');
    if (r.isEmpty) return Text('Nothing ran this $period.', style: muted);

    final lines = <(IconData, String, String, Run?)>[
      if (r.newBest case final best?)
        (
          Icons.emoji_events_outlined,
          'New best',
          '${best.run.name} reached ${best.formatted} ${best.metric} in '
              '${_label(best.project)}, ${(best.gain * 100).round()}% better than before',
          best.run,
        ),
      if (r.biggest case final big?)
        (
          Icons.local_fire_department_outlined,
          'Biggest spender',
          '${_label(big.project)}: ${formatHours(big.hours)}, '
              '${(big.share * 100).round()}% of the $period',
          null,
        ),
      if (r.crashed > 0)
        (
          Icons.warning_amber_rounded,
          'Lost to crashes',
          [
            [
              formatHours(r.lostHours),
              if (r.lostCost case final cost?) formatCost(cost),
            ].join(' · '),
            if (r.lostMostly case final run?) r.crashed == 1 ? run.name : 'mostly ${run.name}',
          ].join(', '),
          r.lostMostly,
        )
      else if (r.started > 0)
        (
          Icons.check_circle_outline,
          'No crashes',
          'Every run that ended this $period finished',
          null,
        ),
    ];
    final totals = [
      if (r.cost case final cost?) formatCost(cost),
      '${r.started} ${r.started == 1 ? 'run' : 'runs'} started',
    ];

    return Container(
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      clipBehavior: Clip.antiAlias,
      child: FoldOpen(
        label: '$heading, $title',
        headerPadding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(heading, style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
            Text(
              [formatHours(r.computeHours), ...totals].join(' · '),
              style: muted?.copyWith(fontFeatures: AppText.tabular),
            ),
          ],
        ),
        openHeader: Text(
          heading,
          style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
        child: Exportable(
          fileName: 'Soliton ${period == 'week' ? 'week ' : ''}$title',
          builder: (context, exportButton) => ColoredBox(
            color: scheme.surface,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 6, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(child: Text(title, style: muted)),
                      exportButton,
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          formatInt(r.computeHours.round()),
                          semanticsLabel: '${formatInt(r.computeHours.round())} compute hours',
                          style: theme.textTheme.displayMedium?.copyWith(
                            height: 1.05,
                            fontFeatures: AppText.tabular,
                          ),
                        ),
                        ExcludeSemantics(
                          child: Text(['compute hours', ...totals].join(' · '), style: muted),
                        ),
                        const SizedBox(height: 8),
                        for (final (icon, title, text, run) in lines)
                          _RecapLine(
                            icon: icon,
                            title: title,
                            text: text,
                            onTap: run == null ? null : () => onOpen(run),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static String _label(String project) => project.isEmpty ? 'No project' : project;
}

class _RecapLine extends StatelessWidget {
  const _RecapLine({required this.icon, required this.title, required this.text, this.onTap});

  final IconData icon;
  final String title;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
      ),
      child: MergeSemantics(
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 18, color: scheme.onSurfaceVariant),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      Text(
                        text,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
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
