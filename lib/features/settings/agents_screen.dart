import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/agent_providers.dart';
import '../../data/agent_repository.dart';
import '../../data/board_providers.dart';
import '../../data/combined_run_repository.dart';
import '../../data/services/backup_saver.dart';
import '../../data/services/saved_servers.dart';
import '../../models/agent.dart';
import '../../models/run.dart';
import '../../shared/clock.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/agent_badge.dart';
import '../../shared/widgets/async_value_view.dart';
import '../../shared/widgets/section_card.dart';
import '../../shared/widgets/spaced_list_view.dart';
import '../board/card_detail.dart';
import 'job_token_section.dart' show copySecret;

/// Settings → Agents: a token for each coding agent (Claude Code, Codex,
/// ...) on each server, to read runs and, with agent access, write notes
/// on them, update board cards and suggest runs; and what agents did.
class AgentsScreen extends ConsumerWidget {
  const AgentsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final places = ref.watch(boardPlacesProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Agents'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: () => ref
              ..invalidate(agentTokensProvider)
              ..invalidate(agentActivityProvider),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) => ListView(
          padding: centeredPadding(
            constraints.maxWidth,
            const EdgeInsets.all(16),
            safeArea: MediaQuery.paddingOf(context),
          ),
          children: [
            Text(
              'Give your coding agent the Soliton skill, so it adds monitoring by itself, and '
              'its own token: with it, an agent can read your runs, data and board; with agent '
              'access it can also write notes on runs, update board cards and suggest runs to '
              'try. No agent token can delete anything.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            const SkillsCard(),
            const SizedBox(height: 16),
            if (places.isEmpty) const Text('Connect a server to give agents a token.'),
            for (final place in places) ...[
              _ServerAgents(server: place.server, named: places.length > 1),
              const SizedBox(height: 16),
            ],
            if (places.isNotEmpty) _ActivityCard(named: places.length > 1),
          ],
        ),
      ),
    );
  }
}

/// A skill to download: who it is for, its file in the app, and where the
/// agent looks for skills.
typedef AgentSkill = ({String title, String agent, String asset, String folder});

/// The skills the app carries (assets/skills, built from the repository's
/// skills/ by tool/make_skill_zips.py). Each zip holds a `soliton/` folder.
const agentSkills = <AgentSkill>[
  (
    title: 'Claude',
    agent: 'Claude Code',
    asset: 'assets/skills/soliton-skill-claude.zip',
    folder: '~/.claude/skills',
  ),
  (
    title: 'ChatGPT',
    agent: 'Codex',
    asset: 'assets/skills/soliton-skill-chatgpt.zip',
    folder: '~/.agents/skills',
  ),
];

/// Settings → Agents → Skills: the Soliton skill for Claude and for ChatGPT
/// (Codex), to download and unzip into the agent's skills folder. With it,
/// the agent adds monitoring by itself; no server or token needed.
class SkillsCard extends ConsumerWidget {
  const SkillsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return SectionCard(
      title: 'Skills',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'With the Soliton skill, your agent adds monitoring by itself whenever it writes or '
            'submits a computation, checks it with soliton doctor, and reads runs back. Download '
            'it, then unzip it into the agent\'s skills folder and restart the agent.',
            style: theme.textTheme.bodySmall,
          ),
          for (final skill in agentSkills) ...[
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(skill.title, style: theme.textTheme.titleSmall),
                      Text('For ${skill.agent}', style: muted),
                    ],
                  ),
                ),
                Builder(
                  builder: (button) => FilledButton.tonalIcon(
                    icon: const Icon(Icons.download_outlined, size: 18),
                    label: const Text('Download'),
                    onPressed: () => _download(button, ref, skill),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            CommandBox(
              'mkdir -p ${skill.folder} && unzip -o ~/Downloads/${_fileName(skill)} '
              '-d ${skill.folder}',
            ),
          ],
          const SizedBox(height: 8),
          Text(
            'Saved somewhere else than Downloads? Change the path. The board, notes on runs and '
            'suggested runs also need an agent token and soliton mcp, below.',
            style: muted,
          ),
        ],
      ),
    );
  }

  static String _fileName(AgentSkill skill) => skill.asset.split('/').last;

  Future<void> _download(BuildContext context, WidgetRef ref, AgentSkill skill) async {
    final messenger = ScaffoldMessenger.of(context);
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null ? null : box.localToGlobal(Offset.zero) & box.size;
    String? message;
    try {
      final data = await rootBundle.load(skill.asset);
      message = await ref
          .read(backupSaverProvider)
          .save(
            _fileName(skill),
            Stream.value(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes)),
            origin: origin,
            mimeType: 'application/zip',
            what: 'Skill',
          );
    } on Object catch (error) {
      message = "Couldn't save the skill. ${describeError(error).message}";
    }
    if (message == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

/// One server's agent tokens (or the demo's), and making a new one.
class _ServerAgents extends ConsumerWidget {
  const _ServerAgents({required this.server, required this.named});

  final SavedServer? server;

  /// Several servers on screen: say which this is.
  final bool named;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final tokens = ref.watch(agentTokensProvider(server?.id));
    final title = named ? server?.name ?? 'Demo' : 'Agent tokens';
    return SectionCard(
      title: title,
      child: switch (tokens) {
        AsyncValue(hasError: true, :final error?) when error is AgentsNotSupportedException => Text(
          'This server is too old for agent tokens: update soliton-server.',
          style: muted,
        ),
        AsyncValue(hasError: true, :final error?) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(describeError(error).message, style: muted),
            TextButton(
              onPressed: () => ref.invalidate(agentTokensProvider(server?.id)),
              child: const Text('Retry'),
            ),
          ],
        ),
        AsyncValue(:final value?) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (value.isEmpty) Text('No agent tokens yet.', style: muted),
            for (final token in value)
              _TokenRow(token: token, onDelete: () => _delete(context, ref, token)),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                icon: const Icon(Icons.add, size: 18),
                label: const Text('New agent token'),
                onPressed: () => _create(context, ref),
              ),
            ),
          ],
        ),
        _ => const Padding(
          padding: EdgeInsets.all(8),
          child: Center(child: CircularProgressIndicator()),
        ),
      },
    );
  }

  Future<void> _create(BuildContext context, WidgetRef ref) async {
    final request = await showDialog<_TokenRequest>(
      context: context,
      builder: (_) => const _NewTokenDialog(),
    );
    if (request == null || !context.mounted) return;
    final NewAgentToken made;
    try {
      made = await ref
          .read(agentActionsProvider)
          .createToken(
            server,
            name: request.name,
            provider: request.provider,
            project: request.project,
            access: request.access,
          );
    } on Object catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text("Couldn't make the token. ${describeError(error).message}")),
          );
      }
      return;
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => NewAgentTokenDialog(made: made, address: server?.address),
    );
  }

  Future<void> _delete(BuildContext context, WidgetRef ref, AgentToken token) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete the token for ${token.name}?'),
        content: const Text(
          "Its agent can't reach the server anymore. Board cards assigned to it stay, shown as "
          'Removed agent.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (yes != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(agentActionsProvider).deleteToken(server, token.id);
    } on Object catch (error) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text("Couldn't delete the token. ${describeError(error).message}")),
        );
    }
  }
}

/// An agent token: its name, its agent's badge, its access and when it was
/// last used.
class _TokenRow extends ConsumerWidget {
  const _TokenRow({required this.token, required this.onDelete});

  final AgentToken token;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final now = ref.watch(clockProvider);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(token.name, style: theme.textTheme.titleSmall),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    AgentBadge(token.agent, tooltip: ''),
                    Text(
                      [
                        token.access.label,
                        switch (token.lastUsedAt) {
                          final at? => 'used ${formatTimeAgo(at, now: now)}',
                          null => 'not used yet',
                        },
                      ].join(' · '),
                      style: muted,
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Delete the token for ${token.name}',
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}

/// What the new-token dialog asks for.
typedef _TokenRequest = ({String name, String provider, String project, AgentAccess access});

/// The name an agent of [provider] usually goes by.
String _defaultName(String provider) => switch (provider) {
  'anthropic' => 'Claude Code',
  'openai' => 'Codex',
  'google' => 'Gemini CLI',
  'cursor' => 'Cursor',
  'github' => 'Copilot',
  _ => '',
};

/// Asks for a new agent token's name, provider, project and access.
class _NewTokenDialog extends StatefulWidget {
  const _NewTokenDialog();

  @override
  State<_NewTokenDialog> createState() => _NewTokenDialogState();
}

class _NewTokenDialogState extends State<_NewTokenDialog> {
  final _name = TextEditingController(text: _defaultName('anthropic'));
  final _other = TextEditingController();
  final _project = TextEditingController();
  var _provider = 'anthropic'; // '' while "Other".
  var _access = AgentAccess.agent;

  @override
  void dispose() {
    _name.dispose();
    _other.dispose();
    _project.dispose();
    super.dispose();
  }

  void _pick(String provider) => setState(() {
    // A name still the previous provider's default follows the new one.
    if (_name.text.trim().isEmpty || _name.text == _defaultName(_provider)) {
      _name.text = _defaultName(provider);
    }
    _provider = provider;
  });

  String get _chosenProvider => _provider.isEmpty ? _other.text.trim() : _provider;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return AlertDialog(
      title: const Text('New agent token'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Agent', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final provider in [...agentProviders, ''])
                    ChoiceChip(
                      label: Text(provider.isEmpty ? 'Other' : agentProviderLabel(provider)),
                      selected: _provider == provider,
                      showCheckmark: false,
                      onSelected: (_) => _pick(provider),
                    ),
                ],
              ),
              if (_provider.isEmpty) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _other,
                  maxLength: 40,
                  decoration: const InputDecoration(
                    labelText: 'Provider',
                    hintText: 'e.g. Mistral',
                    counterText: '',
                    isDense: true,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: _name,
                maxLength: 100,
                decoration: const InputDecoration(
                  labelText: 'Name',
                  hintText: 'e.g. Claude Code on my laptop',
                  counterText: '',
                  isDense: true,
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _project,
                maxLength: 200,
                decoration: const InputDecoration(
                  labelText: 'Project',
                  hintText: 'e.g. fno-experiments',
                  helperText: 'The code repository or workspace it works in.',
                  counterText: '',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 16),
              Text('Access', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              SegmentedButton<AgentAccess>(
                segments: [
                  for (final access in AgentAccess.values)
                    ButtonSegment(value: access, label: Text(access.label)),
                ],
                selected: {_access},
                showSelectedIcon: false,
                onSelectionChanged: (picked) => setState(() => _access = picked.first),
              ),
              const SizedBox(height: 6),
              Text(switch (_access) {
                AgentAccess.read => 'Reads runs, data and the board. Changes nothing.',
                AgentAccess.agent =>
                  'Also writes notes on runs, updates board cards and suggests runs. It '
                      "can't delete anything.",
              }, style: muted),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: _name.text.trim().isEmpty
              ? null
              : () => Navigator.pop<_TokenRequest>(context, (
                  name: _name.text.trim(),
                  provider: _chosenProvider,
                  project: _project.text.trim(),
                  access: _access,
                )),
          child: const Text('Make token'),
        ),
      ],
    );
  }
}

/// A new agent token, shown this once, and how to connect the agent: the
/// setup command asks for the token at a hidden prompt (so it never goes
/// in a command or a shell history), then the agent gets Soliton's MCP
/// server.
class NewAgentTokenDialog extends StatelessWidget {
  const NewAgentTokenDialog({super.key, required this.made, required this.address});

  final NewAgentToken made;

  /// The server's address (null on demo data).
  final String? address;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final provider = made.token.agent.provider;
    final mcp = [
      if (provider != 'openai') ('Claude Code', 'claude mcp add soliton -- python3 -m soliton mcp'),
      if (provider != 'anthropic') ('Codex', 'codex mcp add soliton -- python3 -m soliton mcp'),
    ];
    return AlertDialog(
      title: Text('Token for ${made.token.name}'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(made.secret, style: AppText.mono(context).copyWith(fontSize: 13)),
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  icon: const Icon(Icons.copy_outlined, size: 18),
                  label: const Text('Copy token'),
                  onPressed: () => copySecret(context, made.secret),
                ),
              ),
              Text("It's shown only this once. If you lose it, make a new one.", style: muted),
              const SizedBox(height: 16),
              Text('Connect your agent', style: theme.textTheme.titleSmall),
              const SizedBox(height: 6),
              Text(
                'Where the agent works, run this and paste the token when it asks. It is saved '
                'in ~/.soliton_agent_env, not in the command.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 6),
              CommandBox('soliton setup --agent --server ${address ?? '<server address>'}'),
              const SizedBox(height: 10),
              Text('Then give the agent Soliton:', style: theme.textTheme.bodySmall),
              for (final (name, command) in mcp) ...[
                const SizedBox(height: 6),
                Text(name, style: muted),
                const SizedBox(height: 2),
                CommandBox(command),
              ],
            ],
          ),
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
    );
  }
}

/// A shell command in code type, with a button to copy it.
class CommandBox extends StatelessWidget {
  const CommandBox(this.command, {super.key});

  final String command;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 2, 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(AppTheme.radiusOf(context)),
      ),
      child: Row(
        children: [
          // Plain text: the button copies it, and a long-press target this
          // short would be too small to hit.
          Expanded(child: Text(command, style: AppText.mono(context).copyWith(fontSize: 12))),
          IconButton(
            icon: const Icon(Icons.copy_outlined, size: 16),
            tooltip: 'Copy command',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: command));
              ScaffoldMessenger.maybeOf(context)
                ?..hideCurrentSnackBar()
                ..showSnackBar(const SnackBar(content: Text('Copied the command')));
            },
          ),
        ],
      ),
    );
  }
}

/// What agents did, newest first: each with its agent, when, and (with
/// several servers) where. A run or card that still exists opens on a tap.
class _ActivityCard extends ConsumerStatefulWidget {
  const _ActivityCard({required this.named});

  final bool named;

  @override
  ConsumerState<_ActivityCard> createState() => _ActivityCardState();
}

class _ActivityCardState extends ConsumerState<_ActivityCard> {
  static const shown = 15;
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final activity = ref.watch(agentActivityProvider);
    final runs = {for (final run in ref.watch(boardRunsProvider).value ?? const <Run>[]) run.id};
    final board = ref.watch(boardProvider).value;
    final now = ref.watch(clockProvider);
    return SectionCard(
      title: 'Activity',
      child: switch (activity) {
        AsyncValue(:final value?) when value.isEmpty => Text(
          'Nothing yet. What agents do on your runs and board shows here.',
          style: muted,
        ),
        AsyncValue(:final value?) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final placed in _all ? value : value.take(shown))
              _ActivityRow(
                placed: placed,
                named: widget.named,
                now: now,
                onOpen: _opener(context, placed, runs, board),
              ),
            if (value.length > shown)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _all = !_all),
                  child: Text(_all ? 'Show fewer' : 'Show all ${value.length}'),
                ),
              ),
          ],
        ),
        _ => const Padding(
          padding: EdgeInsets.all(8),
          child: Center(child: CircularProgressIndicator()),
        ),
      },
    );
  }

  /// Opens the run or card [placed] is about, if it is still there.
  VoidCallback? _opener(
    BuildContext context,
    PlacedActivity placed,
    Set<String> runs,
    BoardState? board,
  ) {
    final a = placed.activity;
    if (a.targetId.isEmpty) return null;
    final id = placed.server == null
        ? a.targetId
        : CombinedRunRepository.combinedId(placed.server!.id, a.targetId);
    switch (a.targetKind) {
      case 'run' when runs.contains(id):
        return () => openPooled(context, ref, id);
      case 'card' when board?.byKey(id) != null:
        return () => Navigator.of(context, rootNavigator: true).push(
          MaterialPageRoute<void>(
            fullscreenDialog: true,
            builder: (page) => Scaffold(
              appBar: AppBar(title: const Text('Card')),
              body: CardDetail(cardKey: id, onClosed: () => Navigator.of(page).maybePop()),
            ),
          ),
        );
    }
    return null;
  }
}

class _ActivityRow extends StatelessWidget {
  const _ActivityRow({
    required this.placed,
    required this.named,
    required this.now,
    required this.onOpen,
  });

  final PlacedActivity placed;
  final bool named;
  final DateTime now;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    final a = placed.activity;
    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              switch (a.action) {
                AgentAction.runStarted => Icons.play_circle_outline,
                AgentAction.runNote => Icons.sticky_note_2_outlined,
                AgentAction.cardCreated || AgentAction.cardUpdated => Icons.view_kanban_outlined,
                AgentAction.suggested => Icons.lightbulb_outline,
                AgentAction.other => Icons.smart_toy_outlined,
              },
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(a.summary, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      AgentBadge(a.agent),
                      Text(
                        [
                          if (a.at case final at?) formatTimeAgo(at, now: now),
                          if (named && placed.server != null) placed.server!.name,
                        ].join(' · '),
                        style: muted,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (onOpen != null) Icon(Icons.chevron_right, size: 18, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}
