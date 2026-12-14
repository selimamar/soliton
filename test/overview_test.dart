import 'package:flutter_test/flutter_test.dart';
import 'package:soliton/data/empty_run_repository.dart';
import 'package:soliton/features/overview/overview_charts.dart';
import 'package:soliton/features/overview/overview_data.dart';
import 'package:soliton/features/overview/run_calendar.dart';
import 'package:soliton/features/run_detail/run_detail_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/models/board_card.dart';
import 'package:soliton/models/layer_info.dart';
import 'package:soliton/models/metric_series.dart';
import 'package:soliton/models/run.dart';
import 'package:soliton/models/run_insights.dart';
import 'package:soliton/models/system_info.dart';

import 'test_app.dart';

final now = DateTime(2026, 12, 13, 12);

Run run(
  String id, {
  String project = 'p',
  RunStatus status = RunStatus.finished,
  required Duration ago,
  Duration? length,
  int gpus = 1,
  double? cpuCores,
}) {
  final start = now.subtract(ago);
  return Run(
    id: id,
    name: id,
    project: project,
    host: 'h',
    status: status,
    startedAt: start,
    endedAt: status == RunStatus.live || status == RunStatus.queued
        ? null
        : start.add(length ?? const Duration(hours: 1)),
    currentStep: 0,
    totalSteps: 0,
    currentEpoch: 0,
    totalEpochs: 0,
    hyperparameters: const {},
    architecture: const LayerInfo(name: 'm', type: 'M'),
    lossPreview: const [],
    system: SystemInfo(
      gpus: [for (var i = 0; i < gpus; i++) const GpuInfo(name: 'NVIDIA H100', memoryGb: 80)],
      cpuCores: cpuCores,
    ),
  );
}

void main() {
  group('Overview.of', () {
    test('counts what ran in the period, clipped to it', () {
      final o = Overview.of(
        [
          run('old', ago: const Duration(days: 40)),
          // Started before the 30 days, ended 2 h into them: 2 compute hours count.
          run('across', ago: const Duration(days: 30, hours: 1), length: const Duration(hours: 3)),
          run('two-gpus', ago: const Duration(days: 3), gpus: 2),
          run('crashed', ago: const Duration(days: 2), status: RunStatus.crashed),
          run('live', ago: const Duration(hours: 5), status: RunStatus.live),
          run('queued', ago: const Duration(hours: 1), status: RunStatus.queued),
        ],
        period: OverviewPeriod.month,
        now: now,
      );
      expect([for (final r in o.runs) r.id], ['live', 'crashed', 'two-gpus', 'across']);
      expect(o.live, 1);
      expect(o.crashed, 1);
      expect(o.startedThisWeek, 3);
      // 2 (across) + 2 × 1 (two GPUs) + 1 (crashed) + 5 (live so far).
      expect(o.computeHours, closeTo(10, 1e-9));
      expect(o.cost, closeTo(40, 1e-9), reason: r'H100s at $4 an hour');
    });

    test('"All" starts on the day of the first run', () {
      final o = Overview.of(
        [run('first', ago: const Duration(days: 400)), run('b', ago: const Duration(days: 1))],
        period: OverviewPeriod.all,
        now: now,
      );
      expect(o.from, dayOf(now.subtract(const Duration(days: 400))));
      expect(o.runs, hasLength(2));
    });

    test('no machine price, no cost; the hours still count', () {
      final o = Overview.of(
        [run('cpu', ago: const Duration(days: 1), gpus: 0)],
        period: OverviewPeriod.month,
        now: now,
      );
      expect(o.cost, isNull);
      expect(o.computeHours, closeTo(1, 1e-9));
    });

    test('CPU jobs: an hour each, at the CPU price', () {
      final o = Overview.of(
        [
          run('gpu', ago: const Duration(days: 2), gpus: 2),
          run(
            'cpu',
            ago: const Duration(days: 1),
            gpus: 0,
            cpuCores: 32,
            length: const Duration(hours: 3),
          ),
        ],
        period: OverviewPeriod.month,
        now: now,
      );
      expect(o.computeHours, closeTo(2 + 3, 1e-9));
      // 2 H100-hours at $4, and 3 hours of 32 cores at $0.05.
      expect(o.cost, closeTo(8 + 3 * 32 * 0.05, 1e-9));
      final p = o.projects.single;
      expect(p.compute, closeTo(5, 1e-9));
      expect(p.cpuHours, closeTo(3, 1e-9));
      expect(p.cost, closeTo(o.cost!, 1e-9));
    });

    test('projects: most compute first, compute hours split by the runs\' state', () {
      final o = Overview.of(
        [
          run('a1', project: 'a', ago: const Duration(days: 9), length: const Duration(hours: 2)),
          run('a2', project: 'a', ago: const Duration(days: 3), status: RunStatus.crashed),
          run('a3', project: 'a', ago: const Duration(hours: 3), status: RunStatus.live),
          run(
            'b1',
            project: 'b',
            ago: const Duration(days: 5),
            gpus: 4,
            length: const Duration(hours: 5),
          ),
          run(
            'cpu',
            project: 'c',
            ago: const Duration(days: 2),
            gpus: 0,
            length: const Duration(hours: 30),
          ),
        ],
        period: OverviewPeriod.month,
        now: now,
      );
      // c's 30 hours on CPUs count as much as 30 GPU-hours.
      expect([for (final p in o.projects) p.project], ['c', 'b', 'a']);
      final a = o.projects.last;
      expect(a.computeHours[RunStatus.finished], closeTo(2, 1e-9));
      expect(a.computeHours[RunStatus.crashed], closeTo(1, 1e-9));
      expect(a.computeHours[RunStatus.live], closeTo(3, 1e-9), reason: 'so far');
      expect(a.compute, closeTo(6, 1e-9));
      expect(a.cpuHours, 0);
      expect(a.cost, closeTo(24, 1e-9), reason: r'H100s at $4 an hour');
      expect(o.projects[1].compute, closeTo(20, 1e-9), reason: '4 GPUs for 5 hours');
      final c = o.projects.first;
      expect(c.compute, closeTo(30, 1e-9));
      expect(c.cpuHours, closeTo(30, 1e-9));
    });

    test('progress: the preferred metric, and a step each time the best fell', () {
      LatestMetric m(double min) => LatestMetric(latest: min * 1.1, min: min);
      final o = Overview.of(
        [
          run('first', ago: const Duration(days: 20)),
          run('worse', ago: const Duration(days: 15)),
          run('better', ago: const Duration(days: 10)),
          run('live', ago: const Duration(hours: 2), status: RunStatus.live),
        ],
        period: OverviewPeriod.month,
        now: now,
        metrics: {
          'first': {MetricKeys.relL2: m(0.2), MetricKeys.valLoss: m(0.01)},
          'worse': {MetricKeys.relL2: m(0.3)},
          'better': {MetricKeys.relL2: m(0.1)},
          'live': {MetricKeys.relL2: m(0.05)},
        },
      );
      final p = o.projects.single;
      expect(p.metric, MetricKeys.relL2);
      expect(p.best!.run.id, 'live');
      expect([for (final s in p.progress) s.value], [0.2, 0.1, 0.05]);
      // Run after run in the order they started, each at the compute hours of
      // every run up to it: 1, then 3 (of 1 h runs), then the live one's 2 h
      // so far.
      expect(
        [for (final s in p.progress) s.compute],
        [closeTo(1, 1e-9), closeTo(3, 1e-9), closeTo(5, 1e-9)],
      );
      expect(p.sinceBest, 0, reason: 'a live run counts from now');
    });

    test('progress without any loss logged', () {
      final o = Overview.of(
        [run('sim', ago: const Duration(days: 1))],
        period: OverviewPeriod.month,
        now: now,
      );
      expect(o.projects.single.metric, isNull);
      expect(o.projects.single.best, isNull);
    });
  });

  test('progress: steps along the compute spent, down as the best falls', () {
    LatestMetric m(double min) => LatestMetric(latest: min, min: min);
    final o = Overview.of(
      [
        run('early', ago: const Duration(days: 20), length: const Duration(hours: 10)),
        run('late', ago: const Duration(days: 10), length: const Duration(hours: 10)),
        run('worse', ago: const Duration(days: 5), length: const Duration(hours: 20)),
      ],
      period: OverviewPeriod.month,
      now: now,
      metrics: {
        'early': {MetricKeys.valLoss: m(0.4)},
        'late': {MetricKeys.valLoss: m(0.1)},
        'worse': {MetricKeys.valLoss: m(0.3)},
      },
    );
    final p = o.projects.single;
    expect(p.compute, closeTo(40, 1e-9));
    expect(p.sinceBest, closeTo(20, 1e-9), reason: 'the last 20 compute hours beat nothing');
    final layout = ProgressLayout(p, 310);
    // 10 and 20 of 40 compute hours, inside 5 px either side.
    expect(layout.steps.map((s) => s.dx), [closeTo(80, 0.5), closeTo(155, 0.5)]);
    expect(layout.steps.last.dy, greaterThan(layout.steps.first.dy), reason: 'lower is better');
    expect(layout.steps.every((s) => s.dy >= 0 && s.dy <= ProgressLayout.height), isTrue);
  });

  test('formatHours', () {
    expect(formatHours(0), '0 compute-h');
    expect(formatHours(0.04), '<0.1 compute-h');
    expect(formatHours(3.46), '3.5 compute-h');
    expect(formatHours(1234.4), '1,234 compute-h');
  });

  test('boardSummary: the furthest along column with work in it', () {
    BoardCard card(BoardColumn column) => BoardCard(id: '$column', title: 't', column: column);
    expect(boardSummary(const []), isNull);
    expect(boardSummary([card(BoardColumn.done), card(BoardColumn.done)]), 'Done');
    expect(boardSummary([card(BoardColumn.ideas)]), '1 idea');
    expect(boardSummary([card(BoardColumn.ideas), card(BoardColumn.todo)]), '1 to do');
    expect(
      boardSummary([card(BoardColumn.todo), card(BoardColumn.running), card(BoardColumn.running)]),
      '2 running',
    );
  });

  group('Overview screen', () {
    testWidgets('the sections bar opens it; a project opens its best run', (tester) async {
      await openApp(tester);
      await tester.tap(find.text('Overview'));
      await tester.pumpAndSettle();
      expect(locationOf(tester), '/overview');
      expect(find.text('90 days'), findsOneWidget);
      expect(find.text('Compute'), findsAtLeastNWidgets(2), reason: 'the total and the tab');
      expect(find.text('Calendar'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Progress for the compute'),
        300,
        scrollable: visibleList(),
      );
      expect(find.textContaining('compute-h'), findsWidgets);

      // Scrolled to the top of the list, clear of the sections bar.
      final row = find.text('neural-operators').first;
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      expect(find.text('Compute by project'), findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();
      // Pushed over the Overview: the run's page and its tabs.
      expect(find.byType(RunDetailScreen), findsOneWidget);
      expect(find.text('Layers'), findsOneWidget);

      // Back returns to the Overview, which it was opened from.
      routerOf(tester).pop();
      await tester.pumpAndSettle();
      expect(find.byType(RunDetailScreen), findsNothing);
      expect(find.text('Compute by project'), findsOneWidget);
      expect(locationOf(tester), '/overview');
    });

    testWidgets('with no runs it says so', (tester) async {
      await tester.pumpWidget(buildApp(repository: const EmptyRunRepository()));
      await tester.pumpAndSettle();
      routerOf(tester).go('/overview');
      await tester.pumpAndSettle();
      expect(find.textContaining('No runs in this period'), findsOneWidget);
      expect(find.text('Compute by project'), findsNothing);
    });
  });

  test('runsByDay: by the local day each started, newest first, no queued jobs', () {
    final byDay = runsByDay([
      run('morning', ago: const Duration(hours: 6)),
      run('later', ago: const Duration(hours: 2)),
      run('waiting', ago: const Duration(hours: 1), status: RunStatus.queued),
      run('older', ago: const Duration(days: 3)),
    ]);
    expect([for (final r in byDay[dayOf(now)]!) r.id], ['later', 'morning']);
    expect(byDay[dayOf(now.subtract(const Duration(days: 3)))]!.single.id, 'older');
    expect(byDay.values.expand((d) => d).map((r) => r.id), isNot(contains('waiting')));
  });

  test('weekTitle', () {
    expect(weekTitle(DateTime(2026, 12, 7)), 'Dec 7 – 13, 2026');
    expect(weekTitle(DateTime(2026, 11, 30)), 'Nov 30 – Dec 6, 2026');
    expect(weekTitle(DateTime(2026, 12, 28)), 'Dec 28, 2026 – Jan 3, 2027');
    expect(mondayOf(DateTime(2026, 12, 13)), DateTime(2026, 12, 7), reason: 'a Sunday');
  });

  group('Calendar', () {
    // Wednesday, December 9, 2026.
    final wednesday = DateTime(2026, 12, 9, 12);
    Run at(String id, DateTime start, {RunStatus status = RunStatus.finished}) =>
        run(id, ago: now.difference(start), status: status);
    final runs = [
      at('alpha', DateTime(2026, 12, 9, 10)),
      at('beta', DateTime(2026, 12, 9, 8)),
      at('queued-job', DateTime(2026, 12, 9, 9), status: RunStatus.queued),
      at('gamma', DateTime(2026, 12, 2, 15)),
      at('delta', DateTime(2026, 11, 20, 9)),
    ];

    Future<List<Run>> pump(WidgetTester tester) async {
      final opened = <Run>[];
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RunCalendar(runs: runs, now: wednesday, onOpen: opened.add),
            ),
          ),
        ),
      );
      return opened;
    }

    testWidgets('month: today picked, a tapped day lists its runs', (tester) async {
      final opened = await pump(tester);
      expect(find.text('December 2026'), findsOneWidget);
      expect(find.text('Wednesday, Dec 9 · 2 runs'), findsOneWidget);
      expect(find.text('alpha'), findsOneWidget);
      expect(find.text('queued-job'), findsNothing, reason: 'it has not started');
      expect(find.bySemanticsLabel('December 9, today: 2 runs'), findsOneWidget);

      await tester.tap(find.text('2').first);
      await tester.pump();
      expect(find.text('Wednesday, Dec 2 · 1 run'), findsOneWidget);
      await tester.tap(find.text('gamma'));
      expect(opened.single.id, 'gamma');
    });

    testWidgets('week: seven squares; today picked, another day tapped', (tester) async {
      final opened = await pump(tester);
      await tester.tap(find.text('Week'));
      await tester.pump();
      expect(find.text('Dec 7 – 13, 2026'), findsOneWidget);
      expect(find.text('Dec 7'), findsOneWidget, reason: 'the first square names the month');
      expect(find.bySemanticsLabel('December 9, today: 2 runs'), findsOneWidget);
      expect(find.text('2 runs'), findsOneWidget, reason: "today's square");
      expect(find.text('Wednesday, Dec 9 · 2 runs'), findsOneWidget);
      expect(find.text('alpha'), findsOneWidget);
      expect(find.text('gamma'), findsNothing);

      await tester.tap(find.byTooltip('Previous week'));
      await tester.pump();
      expect(find.text('Nov 30 – Dec 6, 2026'), findsOneWidget);
      expect(find.text('Tap a day to see its runs.'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('December 2: 1 run'));
      await tester.pump();
      await tester.tap(find.text('gamma'));
      expect(opened.single.id, 'gamma');

      await tester.tap(find.text('Today'));
      await tester.pump();
      expect(find.text('Dec 7 – 13, 2026'), findsOneWidget);
    });

    testWidgets('year: one heatmap; a tapped day lists its runs', (tester) async {
      await pump(tester);
      await tester.tap(find.text('Year'));
      await tester.pump();
      expect(find.text('2026'), findsOneWidget);
      expect(
        find.bySemanticsLabel('4 runs started in 2026; the busiest day, December 9, had 2.'),
        findsOneWidget,
      );
      expect(find.text('Wednesday, Dec 9 · 2 runs'), findsOneWidget);

      // The heatmap fills the 800-pixel-wide test screen.
      final map = find.descendant(of: find.byType(YearHeatmap), matching: find.byType(CustomPaint));
      final layout = YearHeatmapLayout(2026, 800);
      await tester.tapAt(
        tester.getTopLeft(map.first) + layout.rectOf(DateTime(2026, 11, 20)).center,
      );
      await tester.pump();
      expect(find.text('Friday, Nov 20 · 1 run'), findsOneWidget);
      expect(find.text('delta'), findsOneWidget);

      // Another view keeps the picked day.
      await tester.tap(find.text('Month'));
      await tester.pump();
      expect(find.text('November 2026'), findsOneWidget);
      expect(find.text('Friday, Nov 20 · 1 run'), findsOneWidget);

      await tester.tap(find.text('Year'));
      await tester.pump();
      await tester.tap(find.byTooltip('Previous year'));
      await tester.pump();
      expect(find.bySemanticsLabel('No runs started in 2025.'), findsOneWidget);
    });
  });

  test('YearHeatmapLayout: a column per week, only the year\'s own days', () {
    final layout = YearHeatmapLayout(2026, 800);
    expect(layout.weeks, 53, reason: 'Mon Dec 29, 2025 to Sun Jan 3, 2027');
    for (final day in [DateTime(2026), DateTime(2026, 6, 15), DateTime(2026, 12, 31)]) {
      expect(layout.dayAt(layout.rectOf(day).center), day);
    }
    // Monday, Dec 29, 2025 shares the first column but isn't drawn.
    expect(layout.dayAt(layout.rectOf(DateTime(2025, 12, 29)).center), isNull);
    expect(layout.dayAt(const Offset(-1, 5)), isNull);
    expect(YearHeatmapLayout(2026, 300).cell, YearHeatmapLayout.minCell, reason: 'scrolls');
  });
}
