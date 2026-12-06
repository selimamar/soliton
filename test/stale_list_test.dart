import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/providers.dart';
import 'package:soliton/data/services/live_updates.dart';
import 'package:soliton/data/services/settings_store.dart';
import 'package:soliton/data/services/token_store.dart';
import 'package:soliton/models/run.dart';

import 'fake_server.dart';
import 'test_app.dart';

/// Demo data whose list can change under the app, like a server's.
class ChangingRepository extends MockRunRepository {
  ChangingRepository() : super(latency: Duration.zero);

  /// Runs the "server" doesn't have (yet).
  final hidden = <String>{};
  var fetched = 0;

  @override
  Future<List<Run>> fetchRuns() async {
    fetched++;
    return [
      for (final run in await super.fetchRuns())
        if (!hidden.contains(run.id)) run,
    ];
  }
}

void main() {
  late ChangingRepository repository;
  late FakeLiveSockets sockets;
  late DateTime now; // The wall clock (the fake one timers use is apart).

  setUp(() {
    repository = ChangingRepository()..hidden.add('resnet50-cifar');
    sockets = FakeLiveSockets();
    now = DateTime(2026, 12, 6, 9);
  });

  Future<void> start(WidgetTester tester) async {
    await tester.pumpWidget(
      buildApp(
        store: MemorySettingsStore({'serverAddress': 'https://runs.example.com'}),
        tokens: MemoryTokenStore('secret'),
        overrides: [
          runRepositoryProvider.overrideWithValue(repository),
          liveSocketConnectorProvider.overrideWithValue(sockets.connect),
          wallClockProvider.overrideWithValue(() => now),
        ],
      ),
    );
    await tester.pumpAndSettle();
    sockets.opened.last.push({'type': 'ready'});
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsNothing);
  }

  Future<void> newRun(WidgetTester tester) async {
    repository.hidden.clear();
    sockets.opened.last.push({
      'type': 'run',
      'event': 'created',
      'runId': 'resnet50-cifar',
      'name': 'resnet50-cifar',
    });
    await tester.pump(LiveUpdates.refreshDelay);
    await tester.pumpAndSettle();
  }

  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('a new run shows on the open list', (tester) async {
    await start(tester);
    await newRun(tester);
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets('a new run shows after coming back from a run', (tester) async {
    await start(tester);
    routerOf(tester).push('/runs/unet-seg');
    await tester.pumpAndSettle();
    await newRun(tester);
    routerOf(tester).pop();
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets('a new run shows after coming back from Compute', (tester) async {
    await start(tester);
    routerOf(tester).go('/compute');
    await tester.pumpAndSettle();
    await newRun(tester);
    routerOf(tester).go('/');
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets('a new run shows after coming back from Settings', (tester) async {
    await start(tester);
    routerOf(tester).push('/settings');
    await tester.pumpAndSettle();
    await newRun(tester);
    routerOf(tester).pop();
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  // The connection died without closing (the computer slept, the network
  // changed): no message, no error, and the server's pings stop arriving.
  testWidgets('a silent connection is replaced, and the list catches up', (tester) async {
    await start(tester);
    final dead = sockets.opened.last;
    repository.hidden.clear(); // A run started; the update never arrives.
    await tester.pump(LiveUpdates.silenceLimit + const Duration(seconds: 1));
    expect(dead.closed, isTrue);
    expect(sockets.opened, hasLength(greaterThan(1)));
    sockets.opened.last.push({'type': 'ready'});
    await tester.pump(LiveUpdates.refreshDelay);
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets("the server's pings keep a quiet connection", (tester) async {
    await start(tester);
    final socket = sockets.opened.last;
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(seconds: 25));
      socket.push({'type': 'ping'});
    }
    await tester.pump();
    expect(socket.closed, isFalse);
    expect(sockets.opened, hasLength(1));
    await closeApp(tester);
  });

  // A phone suspends a backgrounded app, and a laptop's clock for timers
  // stops while it sleeps: coming back, the connection may be dead without
  // the silence timer having run out yet.
  testWidgets('coming back to the app after a while catches up', (tester) async {
    await start(tester);
    final before = repository.fetched;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    repository.hidden.clear();
    now = now.add(const Duration(minutes: 10)); // Timers didn't run meanwhile.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(sockets.opened, hasLength(2));
    sockets.opened.last.push({'type': 'ready'});
    await tester.pump(LiveUpdates.refreshDelay);
    await tester.pumpAndSettle();
    expect(repository.fetched, greaterThan(before));
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });

  testWidgets('a quick look away keeps the connection', (tester) async {
    await start(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 2));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(sockets.opened, hasLength(1));
    await closeApp(tester);
  });

  testWidgets('pull to refresh fetches the list again', (tester) async {
    await start(tester);
    repository.hidden.clear();
    await tester.fling(visibleList(), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();
    expect(find.text('resnet50-cifar'), findsOneWidget);
    await closeApp(tester);
  });
}
