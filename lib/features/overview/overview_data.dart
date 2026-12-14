import 'dart:math' as math;

import '../../models/board_card.dart';
import '../../models/metric_series.dart';
import '../../models/run.dart';
import '../../models/run_cost.dart';
import '../../models/run_insights.dart';

/// How far back the Overview looks.
enum OverviewPeriod {
  month('30 days', 30),
  quarter('90 days', 90),
  all('All', null);

  const OverviewPeriod(this.label, this.days);

  final String label;

  /// Null: since the first run.
  final int? days;
}

/// The metrics a project's progress is judged by, in order of preference:
/// the first one its runs logged. Lower is better for each of them.
const progressMetrics = [MetricKeys.relL2, MetricKeys.valLoss, MetricKeys.trainLoss];

/// Compute hours [run] took over [hours] of running: one per GPU per hour,
/// or one per hour for a job without GPUs (its CPUs).
double computeHoursOf(Run run, double hours) => hours * math.max(1, run.system?.gpus.length ?? 0);

/// The local day [time] falls on (midnight).
DateTime dayOf(DateTime time) {
  final local = time.toLocal();
  return DateTime(local.year, local.month, local.day);
}

/// Everything the Overview shows, worked out from the runs (training runs
/// and simulations) that were going at some point in the period.
class Overview {
  const Overview({
    required this.from,
    required this.to,
    required this.runs,
    required this.training,
    required this.simulations,
    required this.live,
    required this.crashed,
    required this.startedThisWeek,
    required this.computeHours,
    required this.cost,
    required this.projects,
  });

  /// [all] as of [now] over [period]. [metrics]: each run's latest and
  /// lowest value of [progressMetrics] (from `latestMetricsProvider`);
  /// [cards]: the board's cards, for each project's state there.
  factory Overview.of(
    List<Run> all, {
    required OverviewPeriod period,
    required DateTime now,
    Map<String, Map<String, LatestMetric>> metrics = const {},
    List<BoardCard> cards = const [],
  }) {
    final started = [
      for (final r in all)
        if (r.status != RunStatus.queued) r,
    ];
    final from = switch (period.days) {
      final days? => now.subtract(Duration(days: days)),
      null when started.isEmpty => now.subtract(const Duration(days: 30)),
      null => dayOf(started.map((r) => r.startedAt).reduce((a, b) => a.isBefore(b) ? a : b)),
    };
    final runs = [
      for (final r in started)
        if (r.startedAt.isBefore(now) && (r.endedAt ?? now).isAfter(from)) r,
    ]..sort((a, b) => b.startedAt.compareTo(a.startedAt));

    var compute = 0.0;
    double? cost;
    for (final r in runs) {
      final hours = overlap(r, from, now).inSeconds / 3600;
      compute += computeHoursOf(r, hours);
      if (HourlyPrice.of(r.system) case final price?) cost = (cost ?? 0) + price.dollars * hours;
    }

    final byProject = <String, List<Run>>{};
    for (final r in runs) {
      (byProject[r.project] ??= []).add(r);
    }
    final projects = [
      for (final MapEntry(key: project, value: projectRuns) in byProject.entries)
        ProjectOverview.of(
          project,
          projectRuns,
          now: now,
          from: from,
          metrics: metrics,
          cards: [
            for (final c in cards)
              if (c.project == project) c,
          ],
        ),
    ]..sort((a, b) => b.compute.compareTo(a.compute));

    return Overview(
      from: from,
      to: now,
      runs: runs,
      training: runs.where((r) => !r.isSimulation).length,
      simulations: runs.where((r) => r.isSimulation).length,
      live: runs.where((r) => r.status == RunStatus.live).length,
      crashed: runs.where((r) => r.status == RunStatus.crashed).length,
      startedThisWeek: runs
          .where((r) => r.startedAt.isAfter(now.subtract(const Duration(days: 7))))
          .length,
      computeHours: compute,
      cost: cost,
      projects: projects,
    );
  }

  final DateTime from;
  final DateTime to;

  /// The runs going at some point in the period, newest first. Queued
  /// Slurm jobs aren't counted: they haven't run yet.
  final List<Run> runs;

  final int training;
  final int simulations;
  final int live;
  final int crashed;
  final int startedThisWeek;

  /// Compute hours within the period (see [computeHoursOf]): each run's time
  /// in it × its GPUs, or × 1 on CPUs.
  final double computeHours;

  /// Roughly what the period cost (see [HourlyPrice]); null if no run's
  /// machine has a price to go on.
  final double? cost;

  /// Most compute hours first.
  final List<ProjectOverview> projects;

  bool get isEmpty => runs.isEmpty;
}

/// The runs that started on each local day, newest first within a day.
/// Queued jobs, which haven't started yet, are left out.
Map<DateTime, List<Run>> runsByDay(Iterable<Run> runs) {
  final byDay = <DateTime, List<Run>>{};
  for (final r in runs) {
    if (r.status != RunStatus.queued) (byDay[dayOf(r.startedAt)] ??= []).add(r);
  }
  for (final day in byDay.values) {
    day.sort((a, b) => b.startedAt.compareTo(a.startedAt));
  }
  return byDay;
}

/// How long [run] was going between [from] and [to].
Duration overlap(Run run, DateTime from, DateTime to) {
  final start = run.startedAt.isAfter(from) ? run.startedAt : from;
  final runEnd = run.endedAt ?? to;
  final end = runEnd.isBefore(to) ? runEnd : to;
  return end.isAfter(start) ? end.difference(start) : Duration.zero;
}

/// One project's part of the Overview: how much compute it took in the
/// period and how its best result moved as that compute was spent.
class ProjectOverview {
  const ProjectOverview({
    required this.project,
    required this.runs,
    required this.lastActive,
    required this.computeHours,
    required this.cpuHours,
    this.cost,
    this.metric,
    this.best,
    this.progress = const [],
    this.board,
  });

  /// [runs] as of [now], counted from [from] (the period's start).
  factory ProjectOverview.of(
    String project,
    List<Run> runs, {
    required DateTime now,
    DateTime? from,
    Map<String, Map<String, LatestMetric>> metrics = const {},
    List<BoardCard> cards = const [],
  }) {
    final start = from ?? runs.map((r) => r.startedAt).reduce((a, b) => a.isBefore(b) ? a : b);
    double hoursOf(Run r, DateTime until) => overlap(r, start, until).inSeconds / 3600;

    final byStatus = <RunStatus, double>{};
    var cpuHours = 0.0;
    double? cost;
    for (final r in runs) {
      final hours = hoursOf(r, now);
      byStatus[r.status] = (byStatus[r.status] ?? 0) + computeHoursOf(r, hours);
      if (r.system?.gpus.isEmpty ?? true) cpuHours += hours;
      if (HourlyPrice.of(r.system) case final price?) cost = (cost ?? 0) + price.dollars * hours;
    }

    final metric = progressMetrics
        .where((m) => runs.any((r) => _lowest(metrics[r.id]?[m]) != null))
        .firstOrNull;

    // Best so far, run by run in the order they started: each new best at
    // the compute hours of every run up to and including it (live runs so
    // far).
    ({double value, Run run})? best;
    final progress = <ProgressStep>[];
    if (metric != null) {
      final byStart = [...runs]..sort((a, b) => a.startedAt.compareTo(b.startedAt));
      var spent = 0.0;
      for (final r in byStart) {
        spent += computeHoursOf(r, hoursOf(r, now));
        final value = _lowest(metrics[r.id]?[metric]);
        if (value == null || (best != null && value >= best.value)) continue;
        best = (value: value, run: r);
        progress.add((compute: spent, value: value, run: r));
      }
    }

    return ProjectOverview(
      project: project,
      runs: runs,
      lastActive: runs.map((r) => r.endedAt ?? now).reduce((a, b) => a.isAfter(b) ? a : b),
      computeHours: byStatus,
      cpuHours: cpuHours,
      cost: cost,
      metric: metric,
      best: best,
      progress: progress,
      board: boardSummary(cards),
    );
  }

  /// "" for runs without a project.
  final String project;

  String get label => project.isEmpty ? 'No project' : project;

  /// Newest first.
  final List<Run> runs;

  /// When it last had a run going: now if one is live.
  final DateTime lastActive;

  /// Compute hours in the period (see [computeHoursOf]) by the runs' state
  /// (finished, live, crashed).
  final Map<RunStatus, double> computeHours;

  /// The part of [compute] that ran without GPUs, on CPUs.
  final double cpuHours;

  /// Roughly what it cost in the period, GPU and CPU jobs each at their
  /// price (see [HourlyPrice]); null if no run's machine has a price to go
  /// on.
  final double? cost;

  /// Which of [progressMetrics] it is judged by; null if its runs logged
  /// none of them (simulations, say).
  final String? metric;

  /// Its lowest [metric], and the run that reached it.
  final ({double value, Run run})? best;

  /// Each time a run beat every run started before it, in order: the
  /// compute hours of all the runs up to and including it, and its value.
  final List<ProgressStep> progress;

  /// Where the project stands on the board, e.g. "2 running"; null without
  /// cards.
  final String? board;

  /// All the compute hours it took, GPUs and CPUs.
  double get compute => computeHours.values.fold(0.0, (a, b) => a + b);

  /// Compute spent on runs started after the best one: none if it's the
  /// latest.
  double get sinceBest => progress.isEmpty ? 0 : math.max(0, compute - progress.last.compute);

  int get live => runs.where((r) => r.status == RunStatus.live).length;
  int get crashed => runs.where((r) => r.status == RunStatus.crashed).length;
}

/// A new best in a project: the compute hours spent by then and the value.
typedef ProgressStep = ({double compute, double value, Run run});

double? _lowest(LatestMetric? m) {
  final value = m?.min ?? m?.latest;
  return value != null && value.isFinite ? value : null;
}

/// A project's state on the board, from its cards: the furthest along
/// column with work in it ("2 running", "1 to do", "3 ideas"), "Done" when
/// every card is done, null without cards.
String? boardSummary(List<BoardCard> cards) {
  int count(BoardColumn column) => cards.where((c) => c.column == column).length;
  final running = count(BoardColumn.running);
  final todo = count(BoardColumn.todo);
  final ideas = count(BoardColumn.ideas);
  if (running > 0) return '$running running';
  if (todo > 0) return '$todo to do';
  if (ideas > 0) return '$ideas ${ideas == 1 ? 'idea' : 'ideas'}';
  if (cards.isNotEmpty) return 'Done';
  return null;
}
