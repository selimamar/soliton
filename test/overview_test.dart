import 'package:flutter_test/flutter_test.dart';
import 'package:soliton/data/empty_run_repository.dart';
import 'package:soliton/features/overview/overview_charts.dart';
import 'package:soliton/features/overview/lab_clock.dart';
import 'package:soliton/features/overview/overview_data.dart';
import 'package:soliton/features/overview/run_calendar.dart';
import 'package:soliton/features/overview/run_tree.dart';
import 'package:soliton/features/overview/recap.dart';
import 'package:soliton/features/run_detail/run_detail_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/models/board_card.dart';
import 'package:soliton/shared/widgets/fold_open.dart';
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
  Map<String, String> settings = const {},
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
    hyperparameters: settings,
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

    test('best: the preferred metric, the lowest value', () {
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
      expect(p.best!.value, 0.05);
    });

    test('best without any loss logged', () {
      final o = Overview.of(
        [run('sim', ago: const Duration(days: 1))],
        period: OverviewPeriod.month,
        now: now,
      );
      expect(o.projects.single.metric, isNull);
      expect(o.projects.single.best, isNull);
    });
  });

  group('RunLinks', () {
    final runs = [
      for (var i = 0; i < 60; i++)
        run(
          'r$i',
          ago: Duration(hours: 100 - i),
          status: i % 9 == 8 ? RunStatus.queued : RunStatus.finished,
          settings: {
            for (var k = 0; k < 6; k++)
              if ((i + k) % 7 > 0) 'k$k': '${i * (k + 1) % 3}',
          },
        ),
    ];

    test('the closest earlier run is the parent, the latest of those as close', () {
      final started = [
        for (final r in runs)
          if (r.status != RunStatus.queued) r,
      ];
      final parents = <String, String>{};
      for (final (i, r) in started.indexed) {
        int apart(Run e) => {
          ...e.hyperparameters.keys,
          ...r.hyperparameters.keys,
        }.where((k) => e.hyperparameters[k] != r.hyperparameters[k]).length;
        Run? best;
        for (final e in started.take(i)) {
          if (best == null || apart(e) <= apart(best)) best = e;
        }
        if (best == null) continue;
        final keys = {...best.hyperparameters.keys, ...r.hyperparameters.keys}.length;
        if (keys > 0 && apart(best) * 2 <= keys) parents[r.id] = best.id;
      }
      expect(RunLinks.of(runs.reversed.toList()).parents, parents);
      expect(parents, isNotEmpty);
    });

    test('they fit the same runs loaded again, but not changed ones', () {
      final links = RunLinks.of(runs);
      Run again(Run r, [Map<String, Object?> change = const {}]) =>
          Run.fromJson({...r.toJson(), ...change});
      expect(links.fits([for (final r in runs) again(r)]), isTrue);
      expect(links.fits(runs.skip(1).toList()), isFalse, reason: 'one gone');
      expect(links.fits([...runs, run('new', ago: Duration.zero)]), isFalse);
      Run edited(Run r) => r.id == 'r3'
          ? again(r, {
              'hyperparameters': {'k0': 'x'},
            })
          : r;
      expect(links.fits([for (final r in runs) edited(r)]), isFalse);
      Run begun(Run r) => r.id == 'r8' ? again(r, {'status': 'live'}) : r;
      expect(links.fits([for (final r in runs) begun(r)]), isFalse, reason: 'a queued one began');
    });
  });

  group('RunTree', () {
    LatestMetric m(double v) => LatestMetric(latest: v, min: v);
    const base = {'Width': '32', 'Modes': '8', 'Optimizer': 'Adam'};

    test('each run under the earlier one with the closest settings', () {
      final runs = [
        run('a', ago: const Duration(days: 5), settings: base),
        run('b', ago: const Duration(days: 4), settings: {...base, 'Width': '64'}),
        run('c', ago: const Duration(days: 3), settings: {...base, 'Width': '64', 'Modes': '16'}),
        run('d', ago: const Duration(days: 2), settings: {...base, 'Optimizer': 'SGD'}),
        run(
          'e',
          ago: const Duration(days: 1),
          status: RunStatus.crashed,
          settings: {...base, 'Width': '64', 'Modes': '16', 'Dropout': '0.1'},
        ),
        // Nothing in common with the others: a tree of its own.
        run('other', ago: const Duration(hours: 5), settings: const {'Depth': '50'}),
      ];
      final tree = RunTree.of(
        runs,
        metric: MetricKeys.valLoss,
        metrics: {
          'a': {MetricKeys.valLoss: m(0.5)},
          'b': {MetricKeys.valLoss: m(0.4)},
          'c': {MetricKeys.valLoss: m(0.2)},
          'd': {MetricKeys.valLoss: m(0.6)},
        },
      );
      // Depth first: a's children b and d fork; b's only child c continues
      // its line, as does c's only child e.
      expect([for (final n in tree.rows) n.run.id], ['a', 'b', 'c', 'e', 'd', 'other']);
      expect([for (final n in tree.rows) n.column], [0, 1, 1, 1, 1, 0]);
      expect([for (final n in tree.rows) n.parent?.id], [null, 'a', 'b', 'c', 'a', null]);
      expect([for (final n in tree.rows) n.parentRow], [null, 0, 1, 2, 0, null]);
      expect(
        [for (final n in tree.rows) n.outcome],
        [
          TreeOutcome.first,
          TreeOutcome.better,
          TreeOutcome.better,
          TreeOutcome.crashed,
          TreeOutcome.worse,
          TreeOutcome.first,
        ],
      );
      expect(tree.rows[2].changes, ['Modes 8 → 16']);
      expect(tree.rows[3].changes, ['Dropout 0.1']);
      expect(tree.best!.id, 'c');
    });

    test('settingsChanges and settingsDistance', () {
      expect(settingsChanges(const {'a': '1', 'b': '2'}, const {'a': '3', 'c': '4'}), [
        'a 1 → 3',
        'c 4',
        'no b',
      ]);
      expect(settingsDistance(const {'a': '1', 'b': '2'}, const {'a': '3', 'c': '4'}), 3);
      expect(settingsDistance(base, base), 0);
    });

    test('TreeLayout: forks deeper than the last column stay in it', () {
      final rows = [
        for (var i = 0; i < 9; i++)
          TreeNode(
            run: run('r$i', ago: Duration(days: 9 - i)),
            parent: null,
            changes: const [],
            value: null,
            outcome: TreeOutcome.first,
            column: i,
            parentRow: null,
          ),
      ];
      final layout = TreeLayout(rows);
      expect(layout.columns, TreeLayout.maxColumns);
      expect(layout.dotOf(8).dx, layout.dotOf(TreeLayout.maxColumns - 1).dx);
      expect(layout.dotOf(1).dy, 1.5 * TreeLayout.rowHeight);
    });
  });

  group('LabClock', () {
    Run startedAt(String id, int hour, {RunStatus status = RunStatus.finished}) =>
        run(id, ago: now.difference(DateTime(2026, 12, 10, hour, 30)), status: status);

    test('runs by the hour they started; crashes among those that ended', () {
      final clock = LabClock.of([
        for (var i = 0; i < 3; i++) startedAt('late$i', 1, status: RunStatus.crashed),
        startedAt('late-ok', 2),
        for (var i = 0; i < 6; i++) startedAt('day$i', 14),
        startedAt('day-crash', 15, status: RunStatus.crashed),
        startedAt('live', 15, status: RunStatus.live),
        startedAt('waiting', 15, status: RunStatus.queued),
      ]);
      expect(clock.started[1], 3);
      expect(clock.started[15], 2, reason: 'queued jobs are left out');
      expect(clock.totalStarted, 12);
      expect(clock.totalEnded, 11, reason: 'not the live run');
      expect(clock.crashRate, closeTo(4 / 11, 1e-9));
      expect(clock.busiest, 14);
      final risky = clock.riskiest!;
      expect((risky.from, risky.hours), (1, 2));
      expect(risky.contains(2), isTrue);
      expect(risky.contains(3), isFalse);
      // 3 of 4 against 1 of 7: 5.25 times, whole from 3× up.
      expect(risky.sentence, 'Runs started between 1 am and 3 am crash 5× as often (3 of 4).');
    });

    test('no stretch stands out with crashes spread evenly', () {
      final clock = LabClock.of([
        for (var h = 0; h < 24; h++)
          startedAt('r$h', h, status: h.isEven ? RunStatus.crashed : RunStatus.finished),
      ]);
      expect(clock.riskiest, isNull);
      expect(clock.crashRate, 0.5);
    });

    test('hourLabel and LabClockLayout.hourAt', () {
      expect(
        [
          for (final h in [0, 6, 12, 18, 24]) hourLabel(h),
        ],
        ['midnight', '6 am', 'noon', '6 pm', 'midnight'],
      );
      final layout = LabClockLayout(300);
      final c = layout.center;
      final r = (layout.inner + layout.outer) / 2;
      expect(layout.hourAt(c + Offset(1, -r)), 0, reason: 'just right of the top');
      expect(layout.hourAt(c + Offset(r, 1)), 6);
      expect(layout.hourAt(c + Offset(-1, r)), 12);
      expect(layout.hourAt(c + Offset(-r, -1)), 18);
      expect(layout.hourAt(c), isNull, reason: 'the middle');
    });
  });

  group('Recap', () {
    final monday = DateTime(2026, 12, 7);
    LatestMetric m(double v) => LatestMetric(latest: v, min: v);

    test('compute, crashes, the biggest spender and the new best', () {
      final recap = Recap.of(
        [
          // Before the week: the bar to beat.
          run('old', project: 'a', ago: const Duration(days: 10)),
          run(
            'a-week',
            project: 'a',
            ago: const Duration(days: 4),
            gpus: 2,
            length: const Duration(hours: 3),
          ),
          run('b-week', project: 'b', ago: const Duration(days: 3)),
          run(
            'crash',
            project: 'b',
            ago: const Duration(days: 2),
            status: RunStatus.crashed,
            length: const Duration(hours: 2),
          ),
          run('waiting', project: 'b', ago: const Duration(hours: 2), status: RunStatus.queued),
        ],
        from: monday,
        until: DateTime(2026, 12, 14),
        now: now,
        metrics: {
          'old': {MetricKeys.valLoss: m(0.5)},
          'a-week': {MetricKeys.valLoss: m(0.4)},
          'b-week': {MetricKeys.valLoss: m(0.1)},
        },
      );
      // 2 GPUs × 3 h, 1 h, and the 2 h that crashed.
      expect(recap.computeHours, closeTo(9, 1e-9));
      expect(recap.cost, closeTo(36, 1e-9), reason: r'H100s at $4 an hour');
      expect(recap.started, 3);
      expect(recap.crashed, 1);
      expect(recap.lostHours, closeTo(2, 1e-9));
      expect(recap.lostMostly!.id, 'crash');
      expect(recap.biggest!.project, 'a');
      expect(recap.biggest!.share, closeTo(6 / 9, 1e-9));
      // b has nothing before the week to beat.
      expect(recap.newBest!.run.id, 'a-week');
      expect(recap.newBest!.gain, closeTo(0.2, 1e-9));
    });

    test('a week with nothing in it', () {
      final recap = Recap.of(
        [run('old', ago: const Duration(days: 30))],
        from: monday,
        until: DateTime(2026, 12, 14),
        now: now,
      );
      expect(recap.isEmpty, isTrue);
      expect(recap.newBest, isNull);
    });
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
      // The lab clock comes before the boards, which are closed.
      await tester.scrollUntilVisible(find.text('Lab clock'), 300, scrollable: visibleList());
      expect(find.textContaining('of the runs that ended crashed'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('How you got here'),
        300,
        scrollable: visibleList(),
      );
      expect(find.textContaining('most: neural-operators'), findsOneWidget);
      expect(find.textContaining('with two runs or more'), findsOneWidget);
      expect(find.byType(RunTreeBoard), findsNothing);
      await tester.tap(find.text('How you got here'));
      await tester.pumpAndSettle();
      expect(find.byType(RunTreeBoard), findsOneWidget);

      await tester.tap(find.text('Compute by project'));
      await tester.pumpAndSettle();
      expect(find.textContaining('compute-h'), findsWidgets);

      // Scrolled to the top of the list, clear of the sections bar.
      final row = find.descendant(
        of: find.byType(FoldingCard).first,
        matching: find.text('neural-operators'),
      );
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
      // The month's recap, closed.
      expect(find.text('Your month'), findsOneWidget);
      expect(find.textContaining('3 runs started'), findsOneWidget);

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
      // The week's recap under its squares, closed until tapped.
      expect(find.text('Your week'), findsOneWidget);
      expect(find.textContaining('2.0 compute-h'), findsOneWidget);
      expect(find.text('Biggest spender'), findsNothing);
      await tester.tap(find.text('Your week'));
      await tester.pumpAndSettle();
      expect(find.text('Dec 7 – 13, 2026'), findsNWidgets(2), reason: 'the title and the recap');
      expect(find.textContaining('2.0 compute-h ·'), findsNothing, reason: 'not repeated');
      expect(find.bySemanticsLabel('2 compute hours'), findsOneWidget);
      expect(find.text('Biggest spender'), findsOneWidget);

      await tester.tap(find.byTooltip('Previous week'));
      await tester.pump();
      // The recap stays open from week to week.
      expect(find.text('Nov 30 – Dec 6, 2026'), findsNWidgets(2));
      expect(find.text('Tap a day to see its runs.'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('December 2: 1 run'));
      await tester.pump();
      await tester.tap(find.text('gamma'));
      expect(opened.single.id, 'gamma');

      await tester.tap(find.text('Today'));
      await tester.pump();
      expect(find.text('Dec 7 – 13, 2026'), findsNWidgets(2));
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

    group('a busy day', () {
      // [count] runs on Tuesday, December 8, newest first: sweep-00 latest.
      List<Run> day(int count) => [
        for (var i = 0; i < count; i++)
          at('lr-sweep-seed-${'$i'.padLeft(2, '0')}', DateTime(2026, 12, 8, 23, 59 - i)),
      ];

      // A phone-sized screen, the Overview's outer scroll view around it.
      Future<void> pumpDay(WidgetTester tester, List<Run> runs) async {
        tester.view.physicalSize = const Size(360, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: RunCalendar(runs: runs, now: wednesday, onOpen: (_) {}),
              ),
            ),
          ),
        );
        await tester.tap(find.text('8').first);
        await tester.pump();
      }

      testWidgets('many runs: the first 12, then Show all opens and folds them', (tester) async {
        await pumpDay(tester, day(40));
        expect(find.text('Tuesday, Dec 8 · 40 runs'), findsOneWidget);
        expect(find.text('lr-sweep-seed-00'), findsOneWidget);
        expect(find.text('lr-sweep-seed-11'), findsOneWidget);
        expect(find.text('lr-sweep-seed-12'), findsNothing);
        expect(find.text('lr-sweep-seed-39'), findsNothing);

        await tester.ensureVisible(find.text('Show all 40 runs'));
        await tester.tap(find.text('Show all 40 runs'));
        await tester.pump();
        expect(find.text('lr-sweep-seed-39'), findsOneWidget);
        expect(find.text('Show all 40 runs'), findsNothing);

        // Folding from the bottom of the long list brings the day back in view.
        await tester.ensureVisible(find.text('Show fewer'));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(find.text('Tuesday, Dec 8 · 40 runs')).dy, lessThan(0));
        await tester.tap(find.text('Show fewer'));
        await tester.pumpAndSettle();
        expect(find.text('lr-sweep-seed-12'), findsNothing);
        expect(find.text('Show all 40 runs'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('Tuesday, Dec 8 · 40 runs')).dy,
          greaterThanOrEqualTo(0),
        );

        // Another day starts folded again.
        await tester.tap(find.text('Show all 40 runs'));
        await tester.pump();
        await tester.drag(find.byType(SingleChildScrollView), const Offset(0, 5000));
        await tester.pumpAndSettle();
        await tester.tap(find.text('9').first);
        await tester.pump();
        await tester.tap(find.text('8').first);
        await tester.pump();
        expect(find.text('lr-sweep-seed-12'), findsNothing);
      });

      testWidgets('a few runs: all shown, no button', (tester) async {
        await pumpDay(tester, day(16));
        expect(find.text('Tuesday, Dec 8 · 16 runs'), findsOneWidget);
        for (var i = 0; i < 16; i++) {
          expect(find.text('lr-sweep-seed-${'$i'.padLeft(2, '0')}'), findsOneWidget);
        }
        expect(find.textContaining('Show all'), findsNothing);
        expect(find.text('Show fewer'), findsNothing);
      });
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
