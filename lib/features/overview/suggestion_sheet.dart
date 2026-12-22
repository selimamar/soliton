import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/agent_providers.dart';
import '../../shared/clock.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/agent_badge.dart';
import '../../shared/widgets/async_value_view.dart';
import 'run_tree.dart';

/// Opens [suggestion]'s sheet: what it changes, why, who suggested it, and
/// sending it to an agent (a board card) or dismissing it.
Future<void> showSuggestionSheet(BuildContext context, TreeSuggestion suggestion) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SuggestionSheet(suggestion: suggestion),
    );

class SuggestionSheet extends ConsumerStatefulWidget {
  const SuggestionSheet({super.key, required this.suggestion});

  final TreeSuggestion suggestion;

  @override
  ConsumerState<SuggestionSheet> createState() => _SuggestionSheetState();
}

class _SuggestionSheetState extends ConsumerState<SuggestionSheet> {
  var _busy = false;

  Future<void> _answer({required bool accept}) async {
    final messenger = ScaffoldMessenger.of(context);
    final sheet = ModalRoute.of(context);
    setState(() => _busy = true);
    try {
      await ref.read(agentActionsProvider).answer(widget.suggestion.placed, accept: accept);
    } on Object catch (error) {
      if (mounted) setState(() => _busy = false);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              "Couldn't ${accept ? 'send' : 'dismiss'} it. ${describeError(error).message}",
            ),
          ),
        );
      return;
    }
    // Closed by hand meanwhile: what is on top now is the page below.
    if (sheet?.isCurrent ?? false) sheet!.navigator!.pop();
    if (accept) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('Added to the board')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final tree = widget.suggestion;
    final suggestion = tree.placed.suggestion;
    final agent = suggestion.agent;
    final who = agent.name.isNotEmpty ? agent.name : agent.providerLabel;
    final now = ref.watch(clockProvider);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Suggested run', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                AgentBadge(agent, tooltip: ''),
                Text(
                  [
                    'by $who',
                    if (suggestion.createdAt case final at?) formatTimeAgo(at, now: now),
                  ].join(' · '),
                  style: muted,
                ),
              ],
            ),
            const SizedBox(height: 16),
            Text(switch (tree.parent) {
              final parent? => 'From ${parent.name}, change:',
              null when suggestion.project.isNotEmpty => 'A new start in ${suggestion.project}:',
              null => 'A new start:',
            }, style: theme.textTheme.titleSmall),
            const SizedBox(height: 6),
            for (final change in tree.changes)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text('• $change', style: AppText.mono(context).copyWith(fontSize: 13)),
              ),
            if (suggestion.reason.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Why', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              Text(suggestion.reason, style: theme.textTheme.bodyMedium),
            ],
            const SizedBox(height: 16),
            Text(
              'Send to agent puts it on the board in To do, assigned to $who, for it to run.',
              style: muted,
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => _answer(accept: false),
                  child: const Text('Dismiss'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  icon: const Icon(Icons.send_outlined, size: 18),
                  label: const Text('Send to agent'),
                  onPressed: _busy ? null : () => _answer(accept: true),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
