import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../data/providers.dart';
import '../../../models/agent.dart';
import '../../../models/run.dart';
import '../../../shared/clock.dart';
import '../../../shared/formatters.dart';
import '../../../shared/widgets/agent_badge.dart';
import '../../../shared/widgets/fold_open.dart';
import '../../../shared/widgets/section_card.dart';

/// Which coding agent started the run, at the top of its Overview: its
/// badge and name. Nothing for a run started by a person.
class AgentStartedLine extends StatelessWidget {
  const AgentStartedLine({super.key, required this.agent});

  final AgentInfo agent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        AgentBadge(agent),
        ExcludeSemantics(
          child: Text(
            startedBy(agent),
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

/// What coding agents wrote on the run, oldest first, apart from the
/// person's own notes. Shown only when there are some.
class AgentNotesCard extends ConsumerWidget {
  const AgentNotesCard({super.key, required this.run});

  final Run run;

  static bool showsFor(Run run) => run.agentNotes.isNotEmpty;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final now = ref.watch(clockProvider);
    return SectionCard(
      title: 'Agent notes',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, note) in run.agentNotes.indexed) ...[
            if (i > 0) const Divider(height: 20),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                AgentBadge(note.agent),
                if (note.at case final at?) Text(formatTimeAgo(at, now: now), style: muted),
              ],
            ),
            const SizedBox(height: 6),
            SelectableText(note.text, style: theme.textTheme.bodyMedium),
          ],
        ],
      ),
    );
  }
}

/// What the run's monitoring is missing or got wrong (from the server's
/// checks), each with how to fix it. Warnings show open; only suggestions
/// (info), it stays folded. Nothing when all is well, or from a server too
/// old to check.
class MonitoringCard extends ConsumerWidget {
  const MonitoringCard({super.key, required this.runId});

  final String runId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final checks = ref.watch(runChecksProvider(runId)).value ?? const <RunCheck>[];
    if (checks.isEmpty) return const SizedBox.shrink();
    final warnings = checks.where((c) => c.level == CheckLevel.warning).toList();
    final infos = checks.where((c) => c.level == CheckLevel.info).toList();
    final list = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, check) in [...warnings, ...infos].indexed) ...[
          if (i > 0) const SizedBox(height: 14),
          _CheckItem(check: check),
        ],
      ],
    );
    if (warnings.isEmpty) {
      return FoldingCard(
        title: 'Monitoring',
        summary:
            '${infos.length == 1 ? 'One thing' : '${infos.length} things'} to add: '
            '${infos.map((c) => c.title).join(', ')}',
        child: list,
      );
    }
    return SectionCard(
      title: 'Monitoring',
      trailing: Text(
        '${warnings.length} ${warnings.length == 1 ? 'problem' : 'problems'}',
        style: Theme.of(context).textTheme.labelMedium
            ?.copyWith(color: RunStatus.queued.color(Theme.of(context).colorScheme)),
      ),
      child: list,
    );
  }
}

class _CheckItem extends StatelessWidget {
  const _CheckItem({required this.check});

  final RunCheck check;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final warning = check.level == CheckLevel.warning;
    // Amber, as for the health card: a warning, not a crash.
    final accent = warning ? RunStatus.queued.color(scheme) : scheme.onSurfaceVariant;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          warning ? Icons.warning_amber_rounded : Icons.info_outline,
          size: 20,
          color: accent,
          semanticLabel: warning ? 'Warning' : 'Suggestion',
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                check.title,
                style: theme.textTheme.titleSmall?.copyWith(color: warning ? accent : null),
              ),
              if (check.detail.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  check.detail,
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
              if (check.fix.isNotEmpty) ...[const SizedBox(height: 6), _Fix(text: check.fix)],
            ],
          ),
        ),
      ],
    );
  }
}

/// A check's fix, in code type, with a button to copy it.
class _Fix extends StatelessWidget {
  const _Fix({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(AppTheme.radiusOf(context)),
      ),
      child: Row(
        children: [
          Expanded(
            child: SelectableText(text, style: AppText.mono(context).copyWith(fontSize: 12)),
          ),
          IconButton(
            icon: const Icon(Icons.copy_outlined, size: 16),
            tooltip: 'Copy fix',
            visualDensity: VisualDensity.compact,
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(const SnackBar(content: Text('Copied')));
            },
          ),
        ],
      ),
    );
  }
}
