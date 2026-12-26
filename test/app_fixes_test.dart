import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/app/routes.dart';
import 'package:soliton/data/agent_repository.dart';
import 'package:soliton/data/board_providers.dart';
import 'package:soliton/data/board_repository.dart';
import 'package:soliton/data/combined_run_repository.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/providers.dart';
import 'package:soliton/data/services/api_client.dart';
import 'package:soliton/data/services/live_updates.dart';
import 'package:soliton/data/services/saved_servers.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/data/services/settings_store.dart';
import 'package:soliton/data/services/token_store.dart';
import 'package:soliton/features/farm/farm_drawing.dart';
import 'package:soliton/models/agent.dart';
import 'package:soliton/models/board_card.dart';
import 'package:soliton/models/dataset.dart';
import 'package:soliton/models/field_snapshot.dart';
import 'package:soliton/models/run.dart';
import 'package:soliton/shared/formatters.dart';
import 'package:soliton/shared/selection.dart';

import 'fake_server.dart';
import 'test_app.dart';

/// Bugs that needed timing or another device to show: answers that arrive
/// late, a server that is down at first, edits from elsewhere.

const _servers = ServerList(
  servers: [
    SavedServer(id: 's1', name: 'Lab', address: 'https://lab.example.com'),
    SavedServer(id: 's2', name: 'Laptop', address: 'https://laptop.example.com'),
  ],
  tokens: {'s1': 'one', 's2': 'two'},
);

MemorySettingsStore _twoServers() => MemorySettingsStore({
  ServerList.serversKey: _servers.encodeServers(),
  ServerList.currentKey: 's1',
});

/// A keychain whose prompt was refused, until it is allowed.
class _Keychain extends MemoryTokenStore {
  _Keychain(super.token);
  var refused = true;

  @override
  Future<String?> read() async => refused ? throw Exception('User canceled') : token;
}

/// Answers a save when told to.
class _SlowBoard implements BoardSource {
  _SlowBoard(BoardCard card) : cards = {card.id: card};
  final Map<String, BoardCard> cards;
  final waiting = <(BoardCard, Completer<BoardCard>)>[];

  @override
  Future<List<BoardCard>> fetchCards() async => cards.values.toList();

  @override
  Future<BoardCard> saveCard(BoardCard card) {
    final answer = Completer<BoardCard>();
    waiting.add((card, answer));
    return answer.future;
  }

  Future<void> answer({Object? error}) async {
    final (card, answer) = waiting.removeAt(0);
    if (error != null) {
      answer.completeError(error);
    } else {
      cards[card.id] = card;
      answer.complete(card);
    }
    await pumpEventQueue();
  }

  @override
  Future<void> deleteCard(String cardId) async => cards.remove(cardId);
}

/// The server has done it; its answer is on the way until [gate] opens.
class _SlowTokens implements ApiClient {
  _SlowTokens(this.inner, this.gate);
  final ApiClient inner;
  final Future<void> gate;

  @override
  Future<({String token, bool revoked})> rotateToken({bool revokeOthers = false}) async {
    final answer = await inner.rotateToken(revokeOthers: revokeOthers);
    await gate;
    return answer;
  }

  @override
  Future<bool?> jobTokenEnabled() => inner.jobTokenEnabled();

  @override
  Future<Object?> getJson(String path, {Map<String, String>? query}) =>
      inner.getJson(path, query: query);

  @override
  void close() => inner.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SlowAgents implements AgentSource {
  _SlowAgents(this.inner, this.gate);
  final AgentSource inner;
  final Future<void> gate;

  @override
  Future<SuggestionAnswer> answerSuggestion(
    String id, {
    required bool accept,
    String? assignee,
  }) async {
    await gate;
    return inner.answerSuggestion(id, accept: accept, assignee: assignee);
  }

  @override
  Future<List<AgentToken>> fetchTokens() => inner.fetchTokens();

  @override
  Future<List<AgentActivity>> fetchActivity({int limit = 100}) => inner.fetchActivity(limit: limit);

  @override
  Future<List<SuggestedRun>> fetchSuggestions() => inner.fetchSuggestions();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Field snapshots of [bad] (null: of every run) can't be loaded.
class _NoSnapshots extends MockRunRepository {
  _NoSnapshots([this.bad]) : super(latency: Duration.zero);
  String? bad;
  var broken = true;

  @override
  Future<FieldSnapshot> fetchFieldSnapshot(String runId, String name, int step) async =>
      broken && (bad == null || bad == runId)
      ? throw const ServerErrorException(500)
      : super.fetchFieldSnapshot(runId, name, step);
}

class _NoDatasets extends MockRunRepository {
  _NoDatasets() : super(latency: Duration.zero);

  @override
  Future<List<Dataset>> fetchDatasets() async => throw const NotFoundException();
}

class _WrongToken extends MockRunRepository {
  _WrongToken() : super(latency: Duration.zero);

  @override
  Future<List<Run>> fetchRuns() async => throw const UnauthorizedException();
}

/// Pumps for [seconds], without waiting for spinners to stop.
Future<void> _wait(WidgetTester tester, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
}

void main() {
  group('an open card', () {
    late FakeServer server;
    late FakeLiveSockets sockets;

    Map<String, Object?> card(String id, String title) => {
      'id': id, 'title': title, 'project': 'vision', 'column': 'todo', 'position': 0, //
      'notes': 'old notes\n', 'checklist': <Object?>[], 'links': <Object?>[],
      'tag': null, 'due': null,
      'createdAt': '2026-11-14T10:00:00Z', 'updatedAt': '2026-11-14T10:00:00Z',
    };

    Future<void> open(WidgetTester tester) async {
      server = FakeServer();
      server.board['a'] = card('a', 'Tune the ResNet');
      server.board['b'] = card('b', 'Another card');
      sockets = FakeLiveSockets();
      tester.view
        ..physicalSize = const Size(1400, 1600)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        buildApp(
          store: MemorySettingsStore({'serverAddress': 'https://runs.example.com'}),
          tokens: MemoryTokenStore('secret'),
          overrides: [
            apiClientFactoryProvider.overrideWithValue(server.clientFor),
            liveSocketConnectorProvider.overrideWithValue(sockets.connect),
          ],
        ),
      );
      await tester.pumpAndSettle();
      routerOf(tester).go('/board');
      await tester.pumpAndSettle();
      for (final socket in sockets.opened) {
        socket.push({'type': 'ready'});
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tune the ResNet'));
      await tester.pumpAndSettle();
    }

    Finder field(String hint) =>
        find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == hint);

    Future<void> agentWritesNotes(WidgetTester tester) async {
      server.board['a'] = {
        ...server.board['a']!,
        'notes': 'Loss 0.1 after 3 epochs',
        'updatedAt': '2026-11-15T10:00:00Z',
      };
      sockets.opened.last.push({'type': 'board', 'event': 'updated', 'cardId': 'a'});
      await tester.pumpAndSettle();
    }

    Future<void> leaveField(WidgetTester tester) async {
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pumpAndSettle();
    }

    testWidgets("keeps an agent's edit while a field merely has the focus", (tester) async {
      await open(tester);
      await tester.tap(field('Title'));
      await tester.pumpAndSettle();
      await agentWritesNotes(tester);
      expect(find.text('Loss 0.1 after 3 epochs'), findsWidgets, reason: 'shown at once');
      await leaveField(tester);
      expect(server.board['a']!['notes'], 'Loss 0.1 after 3 epochs');
    });

    testWidgets("saves only the field that was edited, beside an agent's edit", (tester) async {
      await open(tester);
      await tester.enterText(field('Title'), 'New title');
      await agentWritesNotes(tester);
      expect(find.text('New title'), findsWidgets, reason: 'still being typed');
      await leaveField(tester);
      expect(server.board['a']!['title'], 'New title');
      expect(server.board['a']!['notes'], 'Loss 0.1 after 3 epochs');
      // Saved: the next edit from elsewhere shows in that field too.
      server.board['a'] = {
        ...server.board['a']!,
        'title': 'Renamed by an agent',
        'updatedAt': '2026-11-16T10:00:00Z',
      };
      sockets.opened.last.push({'type': 'board', 'event': 'updated', 'cardId': 'a'});
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Renamed by an agent'), findsOneWidget);
    });

    testWidgets('opened and left as it was is not saved', (tester) async {
      await open(tester);
      await tester.tap(field('What to try, what you saw, what to do next'));
      await tester.pumpAndSettle();
      await leaveField(tester);
      expect(server.board['a']!['updatedAt'], '2026-11-14T10:00:00Z');
      expect(server.board['a']!['notes'], 'old notes\n');
    });

    testWidgets('reaches the server when it closes with something typed', (tester) async {
      await open(tester);
      await tester.enterText(field('Title'), 'Typed');
      await tester.tap(find.text('Another card').first);
      await tester.pumpAndSettle();
      expect(server.board['a']!['title'], 'Typed');
      expect(server.board['b']!['title'], 'Another card');
      expect(find.textContaining("Couldn't save"), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('saving cards', () {
    const item = ChecklistItem.new;
    final start = BoardCard(
      id: 'x',
      title: 't',
      checklist: [
        item(text: '1'),
        item(text: '2'),
        item(text: '3'),
      ],
    );
    late _SlowBoard source;
    late ProviderContainer container;

    Future<Board> board() async {
      source = _SlowBoard(start);
      container = ProviderContainer(
        overrides: [
          settingsStoreProvider.overrideWithValue(MemorySettingsStore({'demoData': true})),
          boardPlacesProvider.overrideWith(
            (ref) => [
              BoardPlace(server: null, source: source, runs: ref.watch(runRepositoryProvider)),
            ],
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(boardProvider, (_, _) {});
      await container.read(boardProvider.future);
      return container.read(boardProvider.notifier);
    }

    PlacedCard shown() => container.read(boardProvider).value!.byKey('x')!;
    List<bool> done(BoardCard card) => [for (final i in card.checklist) i.done];

    /// As the checkbox does: the card as shown, with one more item ticked.
    BoardCard ticked(int i) => shown().card.copyWith(
      checklist: [
        for (final (j, it) in shown().card.checklist.indexed)
          j == i ? ChecklistItem(text: it.text, done: true) : it,
      ],
    );

    test('quick edits on a slow server are all kept', () async {
      final saves = await board();
      saves.save(shown().withCard(ticked(0))).ignore();
      saves.save(shown().withCard(ticked(1))).ignore();
      expect(source.waiting, hasLength(1), reason: 'one at a time, so in order');
      await source.answer();
      expect(done(shown().card), [true, true, false], reason: 'the older answer changes nothing');
      container.invalidate(boardProvider); // What the first save's live update does.
      await container.read(boardProvider.future);
      expect(done(shown().card), [true, true, false], reason: 'nor does a board without it');
      saves.save(shown().withCard(ticked(2))).ignore();
      await source.answer();
      await source.answer();
      expect(done(source.cards['x']!), [true, true, true]);
      expect(done(shown().card), [true, true, true]);
    });

    test('a failed save shows the card as the server has it, once nothing newer waits', () async {
      final saves = await board();
      final first = saves.save(shown().withCard(ticked(0)));
      final second = saves.save(shown().withCard(ticked(1)));
      final failed = expectLater(first, throwsA(isA<ServerErrorException>()));
      await source.answer(error: const ServerErrorException(500));
      await failed;
      expect(done(shown().card), [true, true, false]);
      final failedToo = expectLater(second, throwsA(isA<ServerErrorException>()));
      await source.answer(error: const ServerErrorException(500));
      await failedToo;
      await container.read(boardProvider.future);
      expect(done(shown().card), [false, false, false]);
    });

    test('a card deleted while it is being saved stays deleted', () async {
      final saves = await board();
      saves.save(shown().withCard(ticked(0))).ignore();
      final deleting = saves.delete('x');
      await source.answer();
      await deleting;
      expect(source.cards, isEmpty);
      expect(container.read(boardProvider).value!.byKey('x'), isNull);
    });
  });

  testWidgets('a new main token is kept and shown when Settings is left meanwhile', (tester) async {
    final server = FakeServer();
    final tokens = MemoryTokenStore('secret');
    final gate = Completer<void>();
    await tester.pumpWidget(
      buildApp(
        store: MemorySettingsStore({'serverAddress': 'https://runs.example.com'}),
        tokens: tokens,
        overrides: [
          apiClientFactoryProvider.overrideWithValue(
            (c) => _SlowTokens(server.clientFor(c), gate.future),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    routerOf(tester).push('/settings').ignore();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('About'), 300, scrollable: visibleList());
    await tester.tap(find.text('New main token'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Make new token'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(containerOf(tester).read(connectionProvider)?.token, server.token);
    expect(ServerList.decodeTokens(tokens.token).values, [server.token], reason: 'saved, too');
    expect(find.text(server.token), findsOneWidget, reason: 'to enter on other devices');
  });

  testWidgets('a suggestion closed while it is being sent leaves the page alone', (tester) async {
    final gate = Completer<void>();
    await tester.pumpWidget(
      buildApp(
        overrides: [
          runRepositoryProvider.overrideWithValue(MockRunRepository(latency: Duration.zero)),
          boardPlacesProvider.overrideWith(
            (ref) => [
              BoardPlace(
                server: null,
                source: ref.watch(demoBoardSourceProvider),
                runs: ref.watch(runRepositoryProvider),
                agents: _SlowAgents(ref.watch(demoAgentSourceProvider), gate.future),
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    routerOf(tester).go('/overview');
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('How you got here'), 300, scrollable: visibleList());
    await tester.tap(find.text('How you got here'));
    await tester.pumpAndSettle();
    final suggestion = find.text('Width 64 → 128');
    await tester.scrollUntilVisible(suggestion, 200, scrollable: visibleList());
    await tester.ensureVisible(suggestion);
    await tester.pumpAndSettle();
    await tester.tap(suggestion);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send to agent'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(400, 10)); // Outside the sheet.
    await tester.pumpAndSettle();
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('How you got here'), findsOneWidget);
    expect(find.text('Added to the board'), findsOneWidget);
  });

  testWidgets('a server that was down at the start: its runs load once it is up', (tester) async {
    final server = FakeServer()..down = true;
    final sockets = FakeLiveSockets();
    await tester.pumpWidget(
      buildApp(
        store: MemorySettingsStore({'serverAddress': 'https://runs.example.com'}),
        tokens: MemoryTokenStore('secret'),
        overrides: [
          apiClientFactoryProvider.overrideWithValue(server.clientFor),
          liveSocketConnectorProvider.overrideWithValue(
            (uri) async => server.down ? throw Exception('refused') : sockets.connect(uri),
          ),
        ],
      ),
    );
    await _wait(tester, 20);
    expect(find.text("Can't reach the server"), findsOneWidget);
    server.down = false;
    for (var i = 0; i < 70 && sockets.opened.isEmpty; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    sockets.opened.last.push({'type': 'ready'});
    await _wait(tester, 3);
    expect(find.text("Can't reach the server"), findsNothing);
    expect(find.text('resnet50-cifar'), findsWidgets);
  });

  testWidgets('two tags removed quickly are both gone', (tester) async {
    final repository = MockRunRepository(latency: const Duration(milliseconds: 300));
    await tester.runAsync(
      () => repository.updateNotes('resnet50-cifar', tags: ['a1', 'b1', 'c1', 'd1']),
    );
    await tester.pumpWidget(buildApp(repository: repository));
    await tester.pumpAndSettle();
    routerOf(tester).go('/runs/resnet50-cifar');
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Tags and notes'), 300, scrollable: visibleList());
    await tester.ensureVisible(find.byTooltip('Remove tag a1'));
    await tester.pumpAndSettle();
    for (final tag in ['a1', 'b1', 'c1']) {
      await tester.tap(find.byTooltip('Remove tag $tag'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text(tag), findsNothing, reason: 'gone at once');
    }
    await tester.pumpAndSettle();
    final after = await tester.runAsync(() => repository.fetchRun('resnet50-cifar'));
    expect(after!.tags, ['d1']);
    expect(find.text('d1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); // Answers still under way.
    await tester.pump(const Duration(seconds: 1));
  });

  for (final (what, act) in [
    ('switching servers', (Servers s) => s.switchTo('s2')),
    ('renaming one', (Servers s) => s.rename('s1', 'Lab 2')),
    (
      'entering one token again',
      (Servers s) => s.connect(ServerConnection.parse('https://lab.example.com', 'new')!),
    ),
  ]) {
    test('after the keychain was refused at the start, $what deletes no token', () async {
      final keychain = _Keychain(_servers.encodeTokens());
      final store = _twoServers();
      final saved = await loadServerToken(keychain, store);
      expect(saved, isNull);
      final container = ProviderContainer(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          tokenStoreProvider.overrideWithValue(keychain),
          savedTokenProvider.overrideWithValue(saved),
        ],
      );
      addTearDown(container.dispose);
      act(container.read(serversProvider.notifier));
      await pumpEventQueue();
      expect(keychain.token, _servers.encodeTokens(), reason: 'still refused: left alone');

      keychain.refused = false;
      act(container.read(serversProvider.notifier));
      await pumpEventQueue();
      final lab = what.startsWith('entering') ? 'new' : 'one';
      expect(ServerList.decodeTokens(keychain.token), {'s1': lab, 's2': 'two'});
      expect(container.read(serversProvider).tokens, {'s1': lab, 's2': 'two'}, reason: 'in use');
    });
  }

  testWidgets('a field snapshot that fails to load says so, with Retry', (tester) async {
    final repository = _NoSnapshots();
    await tester.pumpWidget(buildApp(repository: repository));
    await tester.pumpAndSettle();
    routerOf(tester).go('/runs/fno-navier-stokes?tab=fields');
    await _wait(tester, 20);
    expect(find.text('Retry'), findsOneWidget);
    repository.broken = false;
    await tester.tap(find.text('Retry'));
    await _wait(tester, 3);
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets("comparing fields goes on without a run whose snapshot can't load", (tester) async {
    tester.view
      ..physicalSize = const Size(1200, 6000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const good = 'fno-navier-stokes';
    final plain = MockRunRepository(latency: Duration.zero);
    late final String bad;
    await tester.runAsync(() async {
      Future<Set<String>> outputs(String id) async => {
        for (final f in await plain.fetchFields(id))
          if (f.kind == FieldKind.output && f.steps.isNotEmpty) f.name,
      };
      final names = await outputs(good);
      for (final run in await plain.fetchRuns()) {
        if (run.id == good || run.isSimulation) continue;
        if ((await outputs(run.id)).intersection(names).isEmpty) continue;
        bad = run.id;
        return;
      }
    });
    await tester.pumpWidget(buildApp(repository: _NoSnapshots(bad)));
    await tester.pumpAndSettle();
    routerOf(tester).go(AppRoutes.compare([good, bad]));
    await _wait(tester, 20);
    expect(find.textContaining("Couldn't load"), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Ground truth ($good)'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  test('picking ends when the app shows another server', () {
    final container = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(_twoServers()),
        savedTokenProvider.overrideWithValue(_servers.encodeTokens()),
      ],
    );
    addTearDown(container.dispose);
    container.listen(runSelectionProvider, (_, _) {});
    container.read(runSelectionProvider.notifier).start('resnet50-cifar');
    container.read(serversProvider.notifier).rename('s1', 'Lab 2');
    expect(container.read(runSelectionProvider), ['resnet50-cifar']);
    container.read(serversProvider.notifier).switchTo('s2');
    expect(container.read(runSelectionProvider), isNull);
  });

  test('only servers whose runs are missing are named', () async {
    List<String>? missing;
    final all = CombinedRunRepository([
      (_servers.servers[0], MockRunRepository(latency: Duration.zero)),
      (_servers.servers[1], _NoDatasets()),
      (const SavedServer(id: 's3', name: 'Old', address: 'https://old'), _WrongToken()),
    ], onUnreachable: (names) => missing = names);
    await all.fetchRuns();
    expect(missing, ['Old (wrong token)']);
    missing = null;
    expect(await all.fetchDatasets(), isNotEmpty);
    expect(missing, isNull, reason: 'a list of something else says nothing about runs');
  });

  testWidgets('a farm with very many labels paints them all', (tester) async {
    final cache = FarmTextCache();
    const style = TextStyle(fontSize: 11);
    final canvas = ui.Canvas(ui.PictureRecorder());
    for (var frame = 0; frame < 2; frame++) {
      cache.startFrame();
      for (var i = 0; i < 700; i++) {
        final label = cache.get('$frame.$i', style);
        cache.get('$frame.$i', style, halo: const Color(0xFFFFFFFF)).paint(canvas, Offset.zero);
        label.paint(canvas, Offset.zero);
      }
    }
  });

  test('an end more than a century away is no estimate', () async {
    final runs = await MockRunRepository(latency: Duration.zero).fetchRuns();
    final simulation = runs
        .firstWhere((r) => r.simulation?.tEnd != null && r.status == RunStatus.live)
        .toJson();
    final training = runs.firstWhere((r) => !r.isSimulation && r.status == RunStatus.live).toJson();
    Run at(double time, double tEnd) => Run.fromJson({
      ...simulation,
      'simulation': {
        ...simulation['simulation']! as Map<String, Object?>,
        'time': time,
        'tEnd': tEnd,
        'resumedAtTime': null,
      },
    });
    final endless = Run.fromJson({
      ...training,
      'currentStep': 100,
      'totalSteps': 9007199254740991,
      'resumedAtStep': 0,
    });
    for (final run in [at(4e-10, 1), at(1e-300, 1e300), endless]) {
      final now = run.startedAt.add(const Duration(hours: 1));
      expect(run.estimatedRemainingAt(now), isNull);
      expect(run.estimatedEndAt(now), isNull);
    }
    final half = at(0.5, 1);
    expect(
      half.estimatedRemainingAt(half.startedAt.add(const Duration(hours: 1))),
      const Duration(hours: 1),
    );
  });

  testWidgets('beside the rail, lists keep clear of the notch once', (tester) async {
    tester.view
      ..physicalSize = const Size(956 * 3, 440 * 3)
      ..devicePixelRatio = 3
      ..padding = const FakeViewPadding(left: 62 * 3, right: 62 * 3)
      ..viewPadding = const FakeViewPadding(left: 62 * 3, right: 62 * 3);
    addTearDown(tester.view.reset);
    await openApp(tester);
    final padding = MediaQuery.paddingOf(tester.element(visibleList()));
    expect((padding.left, padding.right), (0, 62));
  });

  test('coordinates just below a thousand', () {
    expect(formatCoordinate(999.4), '999');
    expect(formatCoordinate(999.7), '1000');
    expect(formatCoordinate(99.97), '100');
    expect(formatSeconds(0.9997), '1000 ms');
  });
}
