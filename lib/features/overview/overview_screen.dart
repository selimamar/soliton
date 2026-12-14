import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/routes.dart';
import '../../app/theme.dart';
import '../../data/board_providers.dart';
import '../../data/providers.dart';
import '../../models/metric_series.dart';
import '../../models/run.dart';
import '../../shared/clock.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/async_value_view.dart';
import '../../shared/widgets/section_card.dart';
import '../../shared/widgets/spaced_list_view.dart';
import '../../shared/widgets/stat_tile.dart';
import 'overview_charts.dart';
import 'overview_data.dart';
import 'run_calendar.dart';

/// The period the Overview shows; kept while the app runs.
final overviewPeriodProvider = NotifierProvider<OverviewPeriodSetting, OverviewPeriod>(
  OverviewPeriodSetting.new,
);

class OverviewPeriodSetting extends Notifier<OverviewPeriod> {
  @override
  OverviewPeriod build() => OverviewPeriod.quarter;

  void set(OverviewPeriod period) => state = period;
}

/// All your work at once: how much ran over a period (runs, compute hours,
/// cost, crashes), on which days, how much compute each project took, and
/// how each project's best result moved as that compute was spent.
/// Training runs and simulations alike, from every server shown.
class OverviewScreen extends ConsumerWidget {
  const OverviewScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final period = ref.watch(overviewPeriodProvider);
    final names = progressMetrics.join(',');
    return Scaffold(
      appBar: AppBar(title: const Text('Overview')),
      body: AsyncValueView(
        value: ref.watch(allRunsProvider),
        keepDataWhileReloading: true,
        onRetry: () => ref.invalidate(allRunsProvider),
        data: (all) {
          final overview = Overview.of(
            all,
            period: period,
            now: ref.watch(clockProvider),
            // Both optional: the Overview works without them.
            metrics: ref.watch(latestMetricsProvider(names)).value ?? const {},
            cards: [for (final c in ref.watch(boardProvider).value?.cards ?? const []) c.card],
          );
          void open(Run run) =>
              context.push(run.isSimulation ? AppRoutes.simulation(run.id) : AppRoutes.run(run.id));
          return SpacedListView(
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: SegmentedButton<OverviewPeriod>(
                  segments: [
                    for (final p in OverviewPeriod.values)
                      ButtonSegment(value: p, label: Text(p.label)),
                  ],
                  selected: {period},
                  showSelectedIcon: false,
                  onSelectionChanged: (s) => ref.read(overviewPeriodProvider.notifier).set(s.first),
                ),
              ),
              if (overview.isEmpty)
                const _Message('No runs in this period. Runs and simulations show up here.')
              else ...[
                _Totals(overview),
                SectionCard(
                  title: 'Calendar',
                  trailing: const ActivityLegend(),
                  child: RunCalendar(runs: all, now: overview.to, onOpen: open),
                ),
                SectionCard(
                  title: 'Compute by project',
                  child: _ComputeBoard(overview.projects, onOpen: open),
                ),
                SectionCard(
                  title: 'Progress for the compute',
                  child: _ProgressBoard(overview.projects, onOpen: open),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _Totals extends StatelessWidget {
  const _Totals(this.overview);

  final Overview overview;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final o = overview;
    final details = [
      if (o.simulations > 0) ...['${o.training} training', '${o.simulations} simulations'],
      if (o.live > 0) '${o.live} live',
      '${o.startedThisWeek} started this week',
    ].join(' · ');
    return StatStrip(
      stats: [
        ('Runs', formatInt(o.runs.length)),
        ('Compute', '${formatInt(o.computeHours.round())} h'),
        ('Cost', o.cost == null ? '—' : formatCost(o.cost!)),
        ('Crashed', formatInt(o.crashed)),
      ],
      footer: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        child: Text(
          details,
          style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// What a tap on a project opens: its best run, or its newest.
Run _runToOpen(ProjectOverview p) => p.best?.run ?? p.runs.first;

/// A row of a board: tappable, with a hairline above it.
class _BoardRow extends StatelessWidget {
  const _BoardRow({required this.project, required this.onOpen, required this.child});

  final ProjectOverview project;
  final void Function(Run run) onOpen;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final run = _runToOpen(project);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: Theme.of(context).colorScheme.outlineVariant)),
      ),
      child: MergeSemantics(
        child: Semantics(
          button: true,
          hint: project.best == null ? 'Opens ${run.name}' : 'Opens the best run, ${run.name}',
          child: InkWell(
            onTap: () => onOpen(run),
            child: Padding(padding: const EdgeInsets.symmetric(vertical: 9), child: child),
          ),
        ),
      ),
    );
  }
}

/// A project's name on the left and [right] on the right, one line.
Widget _titleLine(BuildContext context, ProjectOverview p, Widget right) {
  final theme = Theme.of(context);
  return Row(
    crossAxisAlignment: CrossAxisAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: [
      Expanded(
        child: Text(
          p.label,
          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      const SizedBox(width: 12),
      right,
    ],
  );
}

String _plural(int n, String one) => '$n ${n == 1 ? one : '${one}s'}';

/// "Compute by project": each project's compute hours (GPUs and CPUs) as a
/// bar split by its runs' state (crashed is compute that came to nothing),
/// with its cost, most compute first.
/// The first few show; the rest behind "Show n more".
class _ComputeBoard extends StatefulWidget {
  const _ComputeBoard(this.projects, {required this.onOpen});

  final List<ProjectOverview> projects;
  final void Function(Run run) onOpen;

  static const shown = 6;

  @override
  State<_ComputeBoard> createState() => _ComputeBoardState();
}

class _ComputeBoardState extends State<_ComputeBoard> {
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final projects = widget.projects;
    final most = projects.map((p) => p.compute).fold(0.0, math.max);
    final hidden = _all ? 0 : math.max(0, projects.length - _ComputeBoard.shown);
    final rest = projects.skip(projects.length - hidden);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Padding(padding: EdgeInsets.only(bottom: 8), child: ComputeLegend()),
        for (final p in projects.take(projects.length - hidden))
          _BoardRow(
            project: p,
            onOpen: widget.onOpen,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _titleLine(
                  context,
                  p,
                  Text(
                    [
                      formatHours(p.compute),
                      if (p.cost case final cost?) formatCost(cost),
                    ].join(' · '),
                    style: theme.textTheme.bodySmall?.copyWith(fontFeatures: AppText.tabular),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: ComputeBar(project: p, most: most),
                ),
                Text(
                  _computeDetails(p),
                  style: muted,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        if (hidden > 0)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(() => _all = true),
              child: Text(
                'Show $hidden more · ${rest.map((p) => p.label).join(', ')}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
      ],
    );
  }
}

/// "6 runs · 2 live · 8 compute-h crashed · board: 1 running".
String _computeDetails(ProjectOverview p) {
  final sims = p.runs.where((r) => r.isSimulation).length;
  final training = p.runs.length - sims;
  final crashedHours = p.computeHours[RunStatus.crashed] ?? 0;
  return [
    if (training > 0) _plural(training, 'run'),
    if (sims > 0) _plural(sims, 'simulation'),
    if (p.live > 0) '${p.live} live',
    if (crashedHours > 0 && crashedHours >= p.compute - 1e-9)
      'crashed, all ${formatHours(crashedHours)} lost'
    else if (crashedHours > 0)
      '${formatHours(crashedHours)} crashed'
    else if (p.crashed > 0)
      '${p.crashed} crashed',
    if (p.cpuHours > 0 && p.cpuHours >= p.compute - 1e-9)
      'on CPUs'
    else if (p.cpuHours > 0)
      '${formatHours(p.cpuHours)} on CPUs',
    if (p.board case final board?) 'board: $board',
  ].join(' · ');
}

/// "Progress for the compute": each project's best result against the
/// compute its runs took, one after another in the order they started, and
/// how much went into runs after the best one.
/// Projects whose runs logged no loss are named at the end.
class _ProgressBoard extends StatelessWidget {
  const _ProgressBoard(this.projects, {required this.onOpen});

  final List<ProjectOverview> projects;
  final void Function(Run run) onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final judged = [
      for (final p in projects)
        if (p.best != null) p,
    ];
    final others = [
      for (final p in projects)
        if (p.best == null) p.label,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (judged.isNotEmpty) ...[
          const Padding(padding: EdgeInsets.only(bottom: 4), child: ProgressLegend()),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('Across: compute hours, run after run', style: muted),
          ),
        ],
        for (final p in judged) _ProgressRow(p, onOpen: onOpen),
        if (others.isNotEmpty)
          Container(
            padding: EdgeInsets.only(top: judged.isEmpty ? 0 : 9),
            decoration: judged.isEmpty
                ? null
                : BoxDecoration(
                    border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant)),
                  ),
            child: Text(
              judged.isEmpty
                  ? 'No project has logged ${progressMetrics.join(', ')} in this period.'
                  : '${others.join(', ')}: no ${progressMetrics.join(', ')} logged',
              style: muted,
            ),
          ),
      ],
    );
  }
}

class _ProgressRow extends StatelessWidget {
  const _ProgressRow(this.project, {required this.onOpen});

  final ProjectOverview project;
  final void Function(Run run) onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final p = project;
    final best = p.best!;
    final value = p.metric == MetricKeys.relL2
        ? formatRelativeError(best.value)
        : formatMetric(best.value);
    final steps = p.progress.length;
    // Under 2% of the compute since the best run: it's the latest.
    final status = p.sinceBest > p.compute * 0.02
        ? '${formatHours(p.sinceBest)} since without a gain'
        : best.run.status == RunStatus.live
        ? 'still improving'
        : 'best is the latest run';
    return _BoardRow(
      project: p,
      onOpen: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _titleLine(
            context,
            p,
            Text(
              value,
              semanticsLabel: 'best ${p.metric} $value',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w600,
                fontFeatures: AppText.tabular,
              ),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  steps > 1 ? 'best ${p.metric} · $steps steps' : 'best ${p.metric}',
                  style: muted,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(status, style: muted),
            ],
          ),
          const SizedBox(height: 6),
          ProgressChart(project: p),
          const SizedBox(height: 3),
          Row(
            children: [
              Expanded(child: Text('0', style: muted)),
              Text(formatHours(p.compute), style: muted),
            ],
          ),
        ],
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 48),
    child: Text(
      text,
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );
}
