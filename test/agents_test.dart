import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:soliton/data/agent_providers.dart';
import 'package:soliton/data/agent_repository.dart';
import 'package:soliton/data/api_run_repository.dart';
import 'package:soliton/data/board_providers.dart';
import 'package:soliton/data/board_repository.dart';
import 'package:soliton/data/mock/mock_run_repository.dart';
import 'package:soliton/data/services/backup_saver.dart';
import 'package:soliton/data/services/server_connection.dart';
import 'package:soliton/features/overview/run_tree.dart';
import 'package:soliton/features/runs_list/run_groups.dart';
import 'package:soliton/features/runs_list/runs_list_screen.dart';
import 'package:soliton/models/agent.dart';
import 'package:soliton/models/board_card.dart';
import 'package:soliton/models/layer_info.dart';
import 'package:soliton/models/run.dart';
import 'package:soliton/shared/search.dart';
import 'package:soliton/shared/widgets/agent_badge.dart';

import 'fake_server.dart';
import 'storage_test.dart' show FakeSaver;
import 'test_app.dart';

const claude = AgentInfo(provider: 'anthropic', name: 'Claude Code', project: 'fno-experiments');

Map<String, Object?> runJson(String id, {Map<String, Object?>? extra}) => {
  'id': id,
  'name': id,
  'project': 'neural-operators',
  'host': 'Sherlock',
  'status': 'finished',
  'startedAt': '2026-12-01T10:00:00Z',
  'endedAt': '2026-12-01T12:00:00Z',
  'currentStep': 10,
  'totalSteps': 10,
  'currentEpoch': 1,
  'totalEpochs': 1,
  'hyperparameters': <String, String>{},
  'architecture': {'name': 'm', 'type': 'Model'},
  'lossPreview': <Object>[],
  ...?extra,
};

Run treeRun(String id, Duration ago, Map<String, String> settings) => Run(
  id: id,
  name: id,
  project: 'p',
  host: 'h',
  status: RunStatus.finished,
  startedAt: DateTime(2026, 12, 13).subtract(ago),
  endedAt: DateTime(2026, 12, 13).subtract(ago).add(const Duration(hours: 1)),
  currentStep: 0,
  totalSteps: 0,
  currentEpoch: 0,
  totalEpochs: 0,
  hyperparameters: settings,
  architecture: const LayerInfo(name: 'm', type: 'M'),
  lossPreview: const [],
);

/// Demo data, with one run whose monitoring has problems.
class CheckedRepository extends MockRunRepository {
  CheckedRepository({required this.checks}) : super(latency: Duration.zero);

  final List<RunCheck> checks;

  @override
  Future<List<RunCheck>> fetchChecks(String runId) async =>
      runId == 'resnet50-cifar' ? checks : const [];
}

void main() {
  group('models', () {
    test('providers are named as people know them', () {
      expect(agentProviderLabel('anthropic'), 'Claude');
      expect(agentProviderLabel('openai'), 'OpenAI');
      expect(agentProviderLabel('google'), 'Gemini');
      expect(agentProviderLabel('cursor'), 'Cursor');
      expect(agentProviderLabel('github'), 'Copilot');
      expect(agentProviderLabel('mistral'), 'Mistral');
      expect(agentProviderLabel('aider'), 'Aider');
      expect(agentProviderLabel(''), 'Agent');
      expect(claude.label, 'Claude · fno-experiments');
      expect(const AgentInfo(provider: 'openai', name: 'Codex').label, 'OpenAI');
    });

    test('a run says which agent started it, and what agents wrote on it', () {
      final run = Run.fromJson(
        runJson(
          'fno',
          extra: {
            'system': {'agent': claude.toJson()},
            'agentNotes': [
              {
                'seq': 1,
                'at': '2026-12-01T11:00:00Z',
                'agent': 'Codex',
                'provider': 'openai',
                'project': 'cfd',
                'text': 'Width helps.',
              },
            ],
          },
        ),
      );
      expect(run.agent, claude);
      expect(
        run.agentNotes.single.agent,
        const AgentInfo(provider: 'openai', name: 'Codex', project: 'cfd'),
      );
      expect(run.agentNotes.single.text, 'Width helps.');
      expect(run.agentNotes.single.at, DateTime.utc(2026, 12, 1, 11));
      expect(Run.fromJson(run.toJson()), run, reason: 'round trip');
      // Older servers send neither.
      final old = Run.fromJson(runJson('old'));
      expect(old.agent, isNull);
      expect(old.agentNotes, isEmpty);
    });

    test('a card assigned to an agent goes to the server by its token id', () {
      final card = BoardCard.fromJson({
        'id': 'c1',
        'title': 'Try width 128',
        'assignee': {'id': 't1', ...claude.toJson()},
      });
      expect(card.assignee!.id, 't1');
      expect(card.assignee!.agent, claude);
      expect(card.assignee!.label, 'Claude Code');
      expect(card.toJson()['assignee'], 't1');
      expect(card.copyWith(assignee: () => null).toJson()['assignee'], isNull);
      final removed = BoardCard.fromJson({
        'id': 'c2',
        'title': 't',
        'assignee': {'id': 't9', 'name': '', 'provider': '', 'project': '', 'removed': true},
      });
      expect(removed.assignee!.removed, isTrue);
      expect(removed.assignee!.label, 'Removed agent');
      expect(BoardCard.fromJson({'id': 'c3', 'title': 't', 'assignee': null}).assignee, isNull);
    });

    test('the demo board keeps the agent of a card it saves', () async {
      final board = MemoryBoardSource();
      final saved = await board.saveCard(
        const BoardCard(
          id: 'c1',
          title: 't',
          assignee: CardAssignee(id: 't1', agent: claude),
        ),
      );
      expect(saved.assignee!.agent, claude);
    });

    test('a suggested run, and what it changes from its parent', () {
      final s = SuggestedRun.fromJson({
        'id': 'abc',
        'project': 'neural-operators',
        'parent': 'fno-ns-m16-w64',
        'changes': {'width': '128', 'Dropout': '', 'Scheduler': 'cosine'},
        'reason': 'Width helped twice.',
        'status': 'open',
        'cardId': null,
        'createdAt': '2026-12-13T10:00:00Z',
        'agent': {'tokenId': 't1', ...claude.toJson()},
      });
      expect(s.parent, 'fno-ns-m16-w64');
      expect(s.agent, claude);
      expect(s.tokenId, 't1');
      expect(s.status, SuggestionStatus.open);
      // Settings named as the parent names them, ignoring case.
      expect(s.changeLabels(const {'Width': '64', 'Dropout': '0.1'}), [
        'Width 64 → 128',
        'no Dropout',
        'Scheduler cosine',
      ]);
      expect(s.changeLabels(), ['width 128', 'no Dropout', 'Scheduler cosine']);
      expect(SuggestedRun.fromJson(s.toJson()), s);
    });

    test('checks, tokens and activity', () {
      final check = RunCheck.fromJson({
        'id': 'total-steps',
        'level': 'warning',
        'title': 'No total number of steps',
        'detail': 'No progress.',
        'fix': 'Pass total_steps=.',
      });
      expect(check.level, CheckLevel.warning);
      expect(check.fix, 'Pass total_steps=.');
      expect(RunCheck.fromJson({'id': 'x', 'level': 'info', 'title': 't'}).level, CheckLevel.info);

      final token = AgentToken.fromJson({
        'id': 't1',
        ...claude.toJson(),
        'access': 'agent',
        'createdAt': '2026-12-01T10:00:00Z',
        'lastUsedAt': null,
      });
      expect(token.access, AgentAccess.agent);
      expect(token.lastUsedAt, isNull);
      expect(AgentToken.fromJson({'id': 't2', 'access': 'read'}).access, AgentAccess.read);

      final activity = AgentActivity.fromJson({
        'id': 3,
        'at': '2026-12-13T10:00:00Z',
        'tokenId': 't1',
        'agent': 'Claude Code',
        'provider': 'anthropic',
        'project': 'fno-experiments',
        'action': 'run-note',
        'targetKind': 'run',
        'targetId': 'fno',
        'summary': 'Wrote on fno',
      });
      expect(activity.agent, claude);
      expect(activity.action, AgentAction.runNote);
      expect(AgentAction.parse('something-new'), AgentAction.other);
    });
  });

  testWidgets('the badge says the provider and the project', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              AgentBadge(claude),
              AgentBadge(AgentInfo(provider: 'openai', name: 'Codex')),
            ],
          ),
        ),
      ),
    );
    expect(find.text('Claude · fno-experiments'), findsOneWidget);
    expect(find.text('OpenAI'), findsOneWidget);
    expect(find.byIcon(Icons.smart_toy_outlined), findsNWidgets(2));
    expect(
      find.byWidgetPredicate((w) => w is Tooltip && w.message == 'Claude Code'),
      findsOneWidget,
    );
  });

  test('search finds runs by the agent that started them', () async {
    final runs = await MockRunRepository(latency: Duration.zero).fetchRuns();
    List<String> found(String query) => [for (final r in searchRuns(runs, query)) r.id];
    expect(found('claude'), unorderedEquals(['fno-navier-stokes', 'fno-ns-m16-w64']));
    expect(found('fno-experiments'), unorderedEquals(['fno-navier-stokes', 'fno-ns-m16-w64']));
    expect(found('codex'), unorderedEquals(['gpt-tiny', 'burgers-shock-fd']));
    expect(found('openai cfd-solvers'), ['burgers-shock-fd']);
    final fno = runs.firstWhere((r) => r.id == 'fno-navier-stokes');
    expect(matchesSearch('claude code', runSearchFields(fno)), isTrue);
  });

  test('the family tree hangs a suggested run under its parent', () {
    const base = {'Width': '32', 'Modes': '8'};
    final runs = [
      treeRun('a', const Duration(days: 3), base),
      treeRun('b', const Duration(days: 2), {...base, 'Width': '64'}),
      treeRun('c', const Duration(days: 1), {...base, 'Modes': '16'}),
    ];
    PlacedSuggestion suggestion(String id, String? parent, Map<String, String> changes) =>
        PlacedSuggestion(
          null,
          SuggestedRun(id: id, parent: parent, changes: changes, agent: claude, project: 'p'),
        );
    final tree = RunTree.of(
      runs,
      suggestions: [
        suggestion('wider', 'b', const {'width': '128'}),
        suggestion('fresh', null, const {'Depth': '4'}),
        suggestion('lost', 'gone', const {'Width': '16'}),
      ],
    );
    expect([for (final n in tree.rows) n.run.id], ['a', 'b', 'c']);
    final wider = tree.suggestions.first;
    expect(wider.parent!.id, 'b');
    expect(wider.parentRow, 1);
    expect(wider.column, tree.rows[1].column + 1);
    expect(wider.changes, ['Width 64 → 128']);
    // No parent in the tree: a new start.
    expect(tree.suggestions[1].parentRow, isNull);
    expect(tree.suggestions[2].parentRow, isNull);
    expect(tree.suggestions[2].changes, ['Width 16']);

    // Drawn right under its parent; new starts at the end.
    final layout = TreeLayout(tree.rows, suggestions: tree.suggestions);
    expect(
      [
        for (final e in layout.order)
          e is TreeNode ? e.run.id : (e as TreeSuggestion).placed.suggestion.id,
      ],
      ['a', 'b', 'wider', 'c', 'fresh', 'lost'],
    );
    expect(layout.suggestionDotOf(0)!.dy, 2.5 * TreeLayout.rowHeight);
    expect(layout.dotOf(2).dy, 3.5 * TreeLayout.rowHeight);
    // Under a run behind "Show all": not shown.
    final short = TreeLayout(tree.rows.take(1).toList(), suggestions: tree.suggestions);
    expect(short.suggestionDotOf(0), isNull);
  });

  test("an older server's 404s mean no checks and no agents", () async {
    final server = FakeServer();
    final client = server.clientFor(ServerConnection.parse('https://lab.example.com', 'secret')!);
    expect(await ApiRunRepository(client).fetchChecks('resnet50-cifar'), isEmpty);
    final agents = ApiAgentSource(client);
    await expectLater(agents.fetchTokens(), throwsA(isA<AgentsNotSupportedException>()));
    expect(await agents.fetchActivity(), isEmpty);
    expect(await agents.fetchSuggestions(), isEmpty);
  });

  group('demo data', () {
    testWidgets('runs started by agents show their badge; the Overview their notes', (
      tester,
    ) async {
      await openApp(tester);
      await tester.enterText(find.byType(ListSearchField), 'claude');
      await tester.pumpAndSettle();
      expect(find.text('fno-navier-stokes'), findsOneWidget);
      expect(find.text('Claude · fno-experiments'), findsWidgets);

      routerOf(tester).go('/runs/fno-navier-stokes');
      await tester.pumpAndSettle();
      expect(find.text('Started by Claude Code'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Agent notes'), 300, scrollable: visibleList());
      await tester.pumpAndSettle();
      expect(find.textContaining('Leave it running'), findsOneWidget);
    });

    testWidgets('a simulation started by an agent shows its badge in Compute', (tester) async {
      await openApp(tester, '/compute');
      expect(find.text('OpenAI · cfd-solvers'), findsOneWidget);
    });

    testWidgets('Settings → Agents lists the tokens and what agents did', (tester) async {
      await openApp(tester, '/settings');
      await tester.scrollUntilVisible(find.text('Agents'), 200, scrollable: visibleList());
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();
      expect(locationOf(tester), '/settings/agents');
      // Below the Skills card.
      await tester.scrollUntilVisible(find.text('Gemini CLI'), 200, scrollable: visibleList());
      await tester.ensureVisible(find.text('Gemini CLI'));
      await tester.pumpAndSettle();
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('Gemini CLI'), findsOneWidget);
      expect(find.textContaining('Read only · not used yet'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Activity'), 300, scrollable: visibleList());
      await tester.scrollUntilVisible(
        find.text('Wrote on fno-navier-stokes: Validation loss still falling at step 7,000.'),
        200,
        scrollable: visibleList(),
      );
      // A run that exists opens.
      await tester.ensureVisible(
        find.text('Wrote on fno-navier-stokes: Validation loss still falling at step 7,000.'),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.text('Wrote on fno-navier-stokes: Validation loss still falling at step 7,000.'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Started by Claude Code'), findsOneWidget, reason: "the run's Overview");
    });

    testWidgets('the skills for Claude and ChatGPT download from Settings → Agents', (
      tester,
    ) async {
      final saver = FakeSaver();
      await tester.pumpWidget(buildApp(overrides: [backupSaverProvider.overrideWithValue(saver)]));
      await tester.pumpAndSettle();
      routerOf(tester).go('/settings/agents');
      await tester.pumpAndSettle();
      expect(find.text('Skills'), findsOneWidget);
      expect(find.text('For Claude Code'), findsOneWidget);
      expect(find.text('For Codex'), findsOneWidget);
      expect(
        find.text(
          'mkdir -p ~/.agents/skills && unzip -o ~/Downloads/soliton-skill-chatgpt.zip '
          '-d ~/.agents/skills',
        ),
        findsOneWidget,
      );
      for (final (index, name) in [
        (0, 'soliton-skill-claude.zip'),
        (1, 'soliton-skill-chatgpt.zip'),
      ]) {
        await tester.tap(find.text('Download').at(index));
        // The zip comes from the app's assets: real time to read it.
        for (var i = 0; i < 50 && !saver.saved.containsKey(name); i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        await tester.pumpAndSettle();
        expect(saver.types[name], 'application/zip');
        expect(saver.saved[name]!.take(2), 'PK'.codeUnits, reason: 'a zip');
        expect(find.text('Saved to Downloads as $name.'), findsOneWidget);
      }
    });

    testWidgets('a new agent token is shown once, with how to connect the agent', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (
        call,
      ) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await openApp(tester, '/settings/agents');
      // Below the Skills card.
      await tester.scrollUntilVisible(find.text('New agent token'), 200, scrollable: visibleList());
      await tester.ensureVisible(find.text('New agent token'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New agent token'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'OpenAI'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Codex'), findsOneWidget, reason: 'its usual name');
      await tester.enterText(find.widgetWithText(TextField, 'Project'), 'pde-bench');
      await tester.tap(find.text('Make token'));
      await tester.pumpAndSettle();

      expect(find.text('Token for Codex'), findsOneWidget);
      final secret = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((t) => t.data!)
          .firstWhere((t) => t.startsWith('sa_'));
      expect(find.text('soliton setup --agent --server <server address>'), findsOneWidget);
      expect(find.text('codex mcp add soliton -- python3 -m soliton mcp'), findsOneWidget);
      expect(find.text('claude mcp add soliton -- python3 -m soliton mcp'), findsNothing);
      // The token never goes in a command.
      for (final text in tester.widgetList<SelectableText>(find.byType(SelectableText))) {
        if (text.data != secret) expect(text.data, isNot(contains(secret)));
      }
      for (final text in tester.widgetList<Text>(find.byType(Text))) {
        expect(text.data ?? '', isNot(contains(secret)));
      }
      await tester.tap(
        find
            .descendant(of: find.byType(AlertDialog), matching: find.byTooltip('Copy command'))
            .first,
      );
      await tester.pump();
      expect(copied.last, 'soliton setup --agent --server <server address>');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      final tokens = await containerOf(tester).read(agentTokensProvider(null).future);
      expect(
        tokens.last.agent,
        const AgentInfo(provider: 'openai', name: 'Codex', project: 'pde-bench'),
      );
      expect(tokens.last.access, AgentAccess.agent);
    });

    testWidgets('deleting a token asks first', (tester) async {
      await openApp(tester, '/settings/agents');
      // Below the Skills card.
      await tester.scrollUntilVisible(
        find.byTooltip('Delete the token for Gemini CLI'),
        200,
        scrollable: visibleList(),
      );
      await tester.ensureVisible(find.byTooltip('Delete the token for Gemini CLI'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Delete the token for Gemini CLI'));
      await tester.pumpAndSettle();
      expect(find.text('Delete the token for Gemini CLI?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini CLI'), findsNothing);
      expect(find.text('Claude Code'), findsOneWidget);
    });

    testWidgets('a card assigned to an agent shows it, and the card picks another', (tester) async {
      tester.view
        ..physicalSize = const Size(1000, 1600)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await openApp(tester, '/board');
      expect(find.text('OpenAI · cfd-solvers'), findsOneWidget);
      await tester.tap(find.text('Mesh convergence for the wake'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<String?>));
      await tester.pumpAndSettle();
      // Agent access only: not the read-only Gemini CLI.
      expect(find.text('Gemini CLI'), findsNothing);
      await tester.tap(find.text('Claude Code').last);
      await tester.pumpAndSettle();
      final card = containerOf(tester).read(boardProvider).value!.byKey('demo-mesh')!.card;
      expect(card.assignee!.id, 'demo-claude');
      expect(card.assignee!.agent.provider, 'anthropic');
    });

    testWidgets('a suggested run in the family tree goes to the board', (tester) async {
      await openApp(tester, '/overview');
      await tester.scrollUntilVisible(
        find.text('How you got here'),
        300,
        scrollable: visibleList(),
      );
      await tester.tap(find.text('How you got here'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Width 64 → 128'), 200, scrollable: visibleList());
      expect(find.text('suggested, from fno-ns-m16-w64'), findsOneWidget);
      await tester.ensureVisible(find.text('Width 64 → 128'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Width 64 → 128'));
      await tester.pumpAndSettle();
      expect(find.text('Suggested run'), findsOneWidget);
      expect(find.text('From fno-ns-m16-w64, change:'), findsOneWidget);
      expect(find.textContaining('Width 32 → 64 lowered the error'), findsOneWidget);
      await tester.tap(find.text('Send to agent'));
      await tester.pumpAndSettle();
      expect(find.text('Added to the board'), findsOneWidget);
      expect(find.text('Width 64 → 128'), findsNothing, reason: 'no longer open');
      final board = containerOf(tester).read(boardProvider).value!;
      final card = board.byKey('s-demo-wider')!.card;
      expect(card.column, BoardColumn.todo);
      expect(card.assignee!.id, 'demo-claude');
      expect(card.links.single.id, 'fno-ns-m16-w64');
    });
  });

  group('Monitoring card', () {
    Future<void> openRun(WidgetTester tester, List<RunCheck> checks) async {
      await tester.pumpWidget(buildApp(repository: CheckedRepository(checks: checks)));
      await tester.pumpAndSettle();
      routerOf(tester).go('/runs/resnet50-cifar');
      await tester.pumpAndSettle();
    }

    const warning = RunCheck(
      id: 'total-steps',
      level: CheckLevel.warning,
      title: 'No total number of steps',
      detail: "The app can't show progress.",
      fix: 'Pass total_steps= to soliton.init().',
    );
    const info = RunCheck(
      id: 'validation',
      level: CheckLevel.info,
      title: 'No validation metric',
      fix: 'Log "val/loss".',
    );

    testWidgets('warnings show open, with the fix to copy', (tester) async {
      await openRun(tester, [warning, info]);
      await tester.scrollUntilVisible(find.text('Monitoring'), 300, scrollable: visibleList());
      await tester.pumpAndSettle();
      expect(find.text('1 problem'), findsOneWidget);
      expect(find.text('No total number of steps'), findsOneWidget);
      expect(find.text('Pass total_steps= to soliton.init().'), findsOneWidget);
      expect(find.text('No validation metric'), findsOneWidget);
      expect(find.byTooltip('Copy fix'), findsNWidgets(2));
    });

    testWidgets('suggestions alone stay folded', (tester) async {
      await openRun(tester, [info]);
      await tester.scrollUntilVisible(find.text('Monitoring'), 300, scrollable: visibleList());
      await tester.pumpAndSettle();
      expect(find.text('One thing to add: No validation metric'), findsOneWidget);
      expect(find.text('Log "val/loss".'), findsNothing);
      await tester.tap(find.text('Monitoring'));
      await tester.pumpAndSettle();
      expect(find.text('Log "val/loss".'), findsOneWidget);
    });

    testWidgets('nothing when all is well', (tester) async {
      await openRun(tester, const []);
      await tester.scrollUntilVisible(find.text('Hyperparameters'), 300, scrollable: visibleList());
      expect(find.text('Monitoring'), findsNothing);
    });
  });

  test('accepting a demo suggestion assigns the agent that suggested it', () async {
    final board = MemoryBoardSource();
    final agents = MemoryAgentSource.demo(board: board);
    final open = await agents.fetchSuggestions();
    expect(open, hasLength(2));
    final answer = await agents.answerSuggestion(open.first.id, accept: true);
    expect(answer.suggestion.status, SuggestionStatus.accepted);
    expect(answer.card!.assignee!.id, open.first.tokenId);
    expect((await board.fetchCards()).single.id, answer.card!.id);
    await agents.answerSuggestion(open.last.id, accept: false);
    expect(await agents.fetchSuggestions(), isEmpty);
    expect(await board.fetchCards(), hasLength(1), reason: 'dismissed: no card');
  });
}
