import 'package:material_ui/material_ui.dart';

import '../../models/agent.dart';

/// "Started by Claude Code" (or by its provider, without a name).
String startedBy(AgentInfo agent) =>
    'Started by ${agent.name.isNotEmpty ? agent.name : agent.providerLabel}';

/// A coding agent, small: a robot and "Claude · fno-experiments" (its
/// provider, and the project it works in). Hover or long-press for its name.
class AgentBadge extends StatelessWidget {
  const AgentBadge(this.agent, {super.key, this.text, this.tooltip, this.faded = false});

  final AgentInfo agent;

  /// Shown instead of [AgentInfo.label], e.g. "Removed agent".
  final String? text;

  /// Instead of the agent's name, e.g. "Started by Claude Code"; empty for
  /// none (where the name is shown beside it).
  final String? tooltip;

  /// Greyed, for an agent that is gone.
  final bool faded;

  /// What it says: [AgentInfo.label] unless given [text].
  static String textOf(AgentInfo agent, [String? text]) => text ?? agent.label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final color = faded ? scheme.outline : scheme.onSurfaceVariant;
    final label = textOf(agent, text);
    final hint = switch (tooltip ?? agent.name) {
      '' => null,
      final hint => hint,
    };
    final badge = Container(
      padding: const EdgeInsets.fromLTRB(5, 1, 7, 1),
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.smart_toy_outlined, size: 13, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
    final described = Semantics(
      label: hint == null ? 'Agent: $label' : 'Agent: $label, $hint',
      child: ExcludeSemantics(child: badge),
    );
    return hint == null
        ? described
        : Tooltip(message: hint, excludeFromSemantics: true, child: described);
  }
}
