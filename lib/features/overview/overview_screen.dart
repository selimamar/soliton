import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/routes.dart';
import '../../app/theme.dart';
import '../../data/agent_providers.dart';
import '../../data/board_providers.dart';
import '../../data/providers.dart';
import '../../models/run.dart';
import '../../shared/clock.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/async_value_view.dart';
import '../../shared/widgets/fold_open.dart';
import '../../shared/widgets/section_card.dart';
import '../../shared/widgets/spaced_list_view.dart';
import '../../shared/widgets/stat_tile.dart';
import 'overview_charts.dart';
import 'lab_clock.dart';
import 'overview_data.dart';
import 'run_calendar.dart';
import 'run_tree.dart';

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
/// cost, crashes), on which days (with a recap of each week or month), at
/// what hours runs start and crash, and, tapped open, how much compute each
/// project took and how its runs grew from one another.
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
        // Not another server's, though.
        keepDataWhileReloading: !ref.watch(allRunsProvider).isReloading,
        onRetry: () => ref.invalidate(allRunsProvider),
        data: (all) {
          // Both optional: the Overview works without them.
          final metrics = ref.watch(latestMetricsProvider(names)).value ?? const {};
          final overview = Overview.of(
            all,
            period: period,
            now: ref.watch(clockProvider),
            metrics: metrics,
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
                  child: RunCalendar(runs: all, now: overview.to, metrics: metrics, onOpen: open),
                ),
                SectionCard(
                  title: 'Lab clock',
                  child: LabClockView(clock: LabClock.of(overview.runs)),
                ),
                // Long lists: closed until tapped.
                FoldingCard(
                  title: 'Compute by project',
                  summary: _computeSummary(overview.projects),
                  child: _ComputeBoard(overview.projects, onOpen: open),
                ),
                FoldingCard(
                  title: 'How you got here',
                  summary: _treeSummary(overview.projects),
                  child: RunTreeBoard(
                    projects: overview.projects,
                    metrics: metrics,
                    onOpen: open,
                    suggestions: ref.watch(suggestionsProvider).value ?? const [],
                  ),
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

/// "10 projects · most: neural-operators, 44 compute-h".
String _computeSummary(List<ProjectOverview> projects) {
  final top = projects.first;
  return '${_plural(projects.length, 'project')} · most: ${top.label}, ${formatHours(top.compute)}';
}

/// "6 projects with two runs or more".
String _treeSummary(List<ProjectOverview> projects) {
  final n = projects.where((p) => p.runs.length >= 2).length;
  return switch (n) {
    0 => 'No project has two runs yet',
    1 => '1 project with two runs or more',
    _ => '$n projects with two runs or more',
  };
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
