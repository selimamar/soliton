import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/providers.dart';
import 'package:soliton/features/compute/simulations_screen.dart';
import 'package:soliton/models/layer_stats.dart';
import 'package:soliton/models/run.dart';

import 'test_app.dart';

// A live update refreshes allRunsProvider; the lists the screens show
// (runsProvider, simulationsProvider) are rebuilt from it. While that
// happens the screen keeps its list: swapping it for a spinner made it
// flash at every update.
class _CountingLayers extends MockRunRepository {
  _CountingLayers() : super(latency: Duration.zero);

  var fetched = 0;

  @override
  Future<List<LayerStats>> fetchLayerStats(String runId) {
    fetched++;
    return super.fetchLayerStats(runId);
  }
}

/// Many simulations.
class _ManySimulations extends MockRunRepository {
  _ManySimulations() : super(latency: Duration.zero);

  @override
  Future<List<Run>> fetchRuns() async {
    final one = (await super.fetchRuns()).firstWhere((r) => r.isSimulation);
    return [
      for (var i = 0; i < 200; i++)
        Run.fromJson({...one.toJson(), 'id': 'sim-$i', 'name': 'sim $i'}),
    ];
  }
}

void main() {
  testWidgets('a tab out of sight doesn\'t reload until it\'s back', (tester) async {
    final repository = _CountingLayers();
    const run = 'resnet50-cifar';
    await tester.pumpWidget(buildApp(repository: repository));
    await tester.pumpAndSettle();
    routerOf(tester).go('/runs/$run?tab=layers');
    await tester.pumpAndSettle();
    expect(repository.fetched, 1);

    await tester.tap(find.text('Metrics'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 3; i++) {
      containerOf(tester).invalidate(layerStatsProvider(run));
      await tester.pump(const Duration(seconds: 1));
    }
    expect(repository.fetched, 1, reason: 'hidden');

    await tester.tap(find.text('Layers'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing, reason: 'it kept its data');
    await tester.pumpAndSettle();
    expect(repository.fetched, 2, reason: 'and caught up, once');
    containerOf(tester).invalidate(layerStatsProvider(run));
    await tester.pumpAndSettle();
    expect(repository.fetched, 3, reason: 'in sight again');
  });

  testWidgets('a long Compute list builds only the cards near the screen', (tester) async {
    await tester.pumpWidget(buildApp(repository: _ManySimulations()));
    await tester.pumpAndSettle();
    routerOf(tester).go('/compute');
    await tester.pumpAndSettle();
    expect(find.text('sim 0'), findsOneWidget);
    expect(find.byType(SimulationCard, skipOffstage: false).evaluate().length, lessThan(30));
    await tester.scrollUntilVisible(
      find.text('sim 150'),
      400,
      scrollable: visibleList(),
      maxScrolls: 200,
    );
    expect(find.text('sim 150'), findsOneWidget);
  });

  // Slow enough that the refresh is still loading a frame later.
  MockRunRepository slow() => MockRunRepository(latency: const Duration(milliseconds: 300));

  // Removes the app, so the slow repository's timers end with the test.
  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('the runs list stays on screen while it refreshes', (tester) async {
    await tester.pumpWidget(buildApp(repository: slow()));
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);

    containerOf(tester).invalidate(allRunsProvider);
    await tester.pump(); // the refresh has started, not finished
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('resnet50-cifar'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets('so does the simulations list', (tester) async {
    await tester.pumpWidget(buildApp(repository: slow()));
    await tester.pumpAndSettle();
    routerOf(tester).go('/compute');
    await tester.pumpAndSettle();
    final simulation = (await containerOf(tester).read(simulationsProvider.future)).first.name;
    expect(find.text(simulation), findsOneWidget);

    containerOf(tester).invalidate(allRunsProvider);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text(simulation), findsOneWidget);
    await tester.pumpAndSettle();
    await closeApp(tester);
  });
}
