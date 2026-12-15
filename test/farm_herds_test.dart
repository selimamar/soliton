import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/mock/mock_runs.dart';
import 'package:soliton/features/farm/farm_painter.dart';
import 'package:soliton/features/farm/farm_world.dart';
import 'package:soliton/models/run.dart';

import 'test_app.dart';

final _now = DateTime(2026, 11, 13, 12);

Run _template() =>
    buildMockRuns(_now).map((m) => m.run).firstWhere((r) => r.status == RunStatus.finished);

/// [n] finished runs in [project], the first [fresh] of them finished an
/// hour ago and the rest days ago.
List<Run> _project(String project, int n, {int fresh = 0, DateTime? now}) {
  final t = now ?? _now;
  return [
    for (var i = 0; i < n; i++)
      Run.fromJson({
        ..._template().toJson(),
        'id': '$project-$i',
        'name': '$project-$i',
        'project': project,
        'status': 'finished',
        'startedAt': t.subtract(Duration(days: 4 + i)).toIso8601String(),
        'endedAt': t
            .subtract(i < fresh ? const Duration(hours: 1) : Duration(days: 3 + i))
            .toIso8601String(),
      }),
  ];
}

/// [n] live runs, for the nest.
List<Run> _eggs(int n) => [
  for (var i = 0; i < n; i++)
    Run.fromJson({
      ..._template().toJson(),
      'id': 'egg-$i',
      'name': 'egg-$i',
      'status': 'live',
      'endedAt': null,
    }),
];

FarmWorld _world(List<Run> runs, {Map<String, int> ranks = const {}}) {
  final world = FarmWorld(seed: 3, animate: false)
    ..resize(const Size(360, 600))
    ..sync(runs);
  return world..setGroups(
    {
      for (final r in runs)
        if (r.status == RunStatus.finished) r.id: r.project,
    },
    ranks,
    _now,
  );
}

void main() {
  test('a farm with room keeps every animal out on its own', () {
    final world = _world(_project('small', 5));
    expect(world.herds, isEmpty);
    expect(world.shownDucks.length, 5);
  });

  test('past capacity, the biggest groups fold into herds, led by their best', () {
    final runs = [..._project('navier-stokes', 30), ..._project('darcy', 8)];
    final world = _world(runs, ranks: {'navier-stokes-7': 1, 'navier-stokes-2': 2});
    expect(runs.length, greaterThan(world.capacity));
    expect(world.shownDucks.length, lessThanOrEqualTo(world.capacity));
    final herd = world.herdOf('navier-stokes')!;
    expect(herd.size, 30);
    expect(herd.leader.id, 'navier-stokes-7');
    expect(herd.members[1].id, 'navier-stokes-2');
    expect(herd.members.where((d) => d.show == DuckShow.behind).length, 3);
    // Tapping the leader opens the herd, not one run.
    expect(world.hitTest(herd.leader.position.translate(0, -10)), herd.id);
    expect(world.hitTest(world.herdLabelRect(herd).centerRight.translate(-6, 0)), herd.id);
  });

  test('runs that finished in the last day stay out of the herd', () {
    final world = _world(_project('navier-stokes', 40, fresh: 3));
    final herd = world.herdOf('navier-stokes')!;
    expect(herd.size, 37);
    for (var i = 0; i < 3; i++) {
      final duck = world.ducks.firstWhere((d) => d.id == 'navier-stokes-$i');
      expect((duck.fresh, duck.shown, duck.herd), (true, true, null));
    }
  });

  test('opening a herd lays just that group out in rows, best first', () {
    final runs = [..._project('navier-stokes', 30), ..._project('darcy', 8)];
    final world = _world(runs, ranks: {'navier-stokes-7': 1})..openHerd('navier-stokes');
    expect(world.herds, isEmpty);
    final shown = world.shownDucks.toList();
    expect(shown.map((d) => d.run.project).toSet(), {'navier-stokes'});
    expect(shown.length, 30);
    final first = world.openMembers.first;
    expect(first.id, 'navier-stokes-7');
    for (final duck in shown) {
      expect(duck.position.dy, greaterThanOrEqualTo(first.position.dy - 0.1));
    }
    // Back on the farm, the herd folds up again.
    world.openHerd(null);
    expect(world.herdOf('navier-stokes'), isNotNull);
  });

  test('the nest holds eight eggs; the rest are a count', () {
    final world = _world([..._project('p', 3), ..._eggs(13)]);
    expect(world.nestedEggs.length, FarmWorld.nestEggs);
    expect(world.eggsLeftOver, 5);
    expect(world.hitTest(world.nestedEggs.first.centre), world.nestedEggs.first.id);
  });

  testWidgets('a herd opens to its group, and Back or Esc closes it', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: true,
    );
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    tester.view.physicalSize = const Size(360 * 3, 700 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(buildApp(repository: _CrowdedRepository()));
    await tester.pumpAndSettle();
    routerOf(tester).go('/farm');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    Future<void> open() async {
      tester.semantics.tap(find.semantics.byLabel(RegExp(r'^navier-stokes, herd of 40, best ')));
      await tester.pumpAndSettle();
      expect(find.text('navier-stokes · 40'), findsOneWidget);
    }

    await open();
    final paint = find.byWidgetPredicate(
      (w) => w is CustomPaint && w.painter is FarmCreaturesPainter,
    );
    final world = (tester.widget<CustomPaint>(paint).painter! as FarmCreaturesPainter).world;
    expect(world.shownDucks.length, 40);
    // An animal in the herd still opens its sheet; Back closes the sheet,
    // then the herd, then the farm.
    tester.semantics.tap(find.semantics.byLabel(RegExp(r'^navier-stokes-5, ')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Close'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Close'), findsNothing);
    expect(find.text('navier-stokes · 40'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('navier-stokes · 40'), findsNothing);
    expect(locationOf(tester), '/farm');

    await open();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('navier-stokes · 40'), findsNothing);

    await open();
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.pumpAndSettle();
    expect(find.text('navier-stokes · 40'), findsNothing);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });
}

/// The demo data with forty more finished runs in one project.
class _CrowdedRepository extends MockRunRepository {
  _CrowdedRepository() : super(latency: Duration.zero);

  @override
  Future<List<Run>> fetchRuns() async => [
    ...await super.fetchRuns(),
    ..._project('navier-stokes', 40, now: DateTime.now()),
  ];
}
