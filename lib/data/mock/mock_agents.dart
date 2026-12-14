import '../../models/agent.dart';
import '../../models/metric_series.dart';
import '../../models/run.dart';

/// The demo's coding agents: Claude Code on the neural operators, Codex on
/// the solvers, and a read-only Gemini CLI making figures.
const demoClaude = AgentInfo(
  provider: 'anthropic',
  name: 'Claude Code',
  project: 'fno-experiments',
);
const demoCodex = AgentInfo(provider: 'openai', name: 'Codex', project: 'cfd-solvers');
const demoGemini = AgentInfo(provider: 'google', name: 'Gemini CLI', project: 'paper-figures');

/// The demo agent tokens' ids (the demo board assigns a card to Codex).
const demoClaudeTokenId = 'demo-claude';
const demoCodexTokenId = 'demo-codex';

/// The agent that started each demo run, if one did.
AgentInfo? mockRunAgent(String runId) => switch (runId) {
  'fno-navier-stokes' || 'fno-ns-m16-w64' => demoClaude,
  'gpt-tiny' => const AgentInfo(provider: 'openai', name: 'Codex', project: 'tiny-lm'),
  'burgers-shock-fd' => demoCodex,
  _ => null,
};

/// What the demo agents wrote on the demo runs, oldest first.
List<AgentNote> mockAgentNotes(String runId, DateTime now) => switch (runId) {
  'fno-ns-m16-w64' => [
    AgentNote(
      seq: 1,
      at: now.subtract(const Duration(hours: 19, minutes: 40)),
      agent: demoClaude,
      text:
          'Best of the sweep. Going from 8 to 16 modes helped more than doubling the width; '
          'the validation error was still falling at the end, so a longer run should help.',
    ),
  ],
  'fno-navier-stokes' => [
    AgentNote(
      seq: 1,
      at: now.subtract(const Duration(hours: 1, minutes: 45)),
      agent: demoClaude,
      text: 'Started from the sweep, at a finer resolution and 12 modes to fit the L40S.',
    ),
    AgentNote(
      seq: 2,
      at: now.subtract(const Duration(minutes: 20)),
      agent: demoClaude,
      text: 'Validation loss still falling at step 7,000. Leave it running.',
    ),
  ],
  'burgers-shock-fd' => [
    AgentNote(
      seq: 1,
      at: now.subtract(const Duration(hours: 1, minutes: 30)),
      agent: demoCodex,
      text:
          'It blew up where the shock forms: the CFL number went above 1. Halving the time '
          'step or adding a flux limiter should fix it.',
    ),
  ],
  _ => const [],
};

/// The demo's agent tokens.
List<AgentToken> demoAgentTokens(DateTime now) => [
  AgentToken(
    id: demoClaudeTokenId,
    agent: demoClaude,
    access: AgentAccess.agent,
    createdAt: now.subtract(const Duration(days: 12)),
    lastUsedAt: now.subtract(const Duration(minutes: 20)),
  ),
  AgentToken(
    id: demoCodexTokenId,
    agent: demoCodex,
    access: AgentAccess.agent,
    createdAt: now.subtract(const Duration(days: 6)),
    lastUsedAt: now.subtract(const Duration(hours: 3)),
  ),
  AgentToken(
    id: 'demo-gemini',
    agent: demoGemini,
    createdAt: now.subtract(const Duration(days: 2)),
  ),
];

/// What the demo agents did, newest first.
List<AgentActivity> demoAgentActivity(DateTime now) {
  AgentActivity entry(
    int id,
    Duration ago,
    AgentInfo agent,
    AgentAction action,
    String kind,
    String target,
    String summary, {
    String? token,
  }) => AgentActivity(
    id: id,
    at: now.subtract(ago),
    tokenId: token,
    agent: agent,
    action: action,
    targetKind: kind,
    targetId: target,
    summary: summary,
  );
  return [
    entry(
      7,
      const Duration(minutes: 20),
      demoClaude,
      AgentAction.runNote,
      'run',
      'fno-navier-stokes',
      'Wrote on fno-navier-stokes: Validation loss still falling at step 7,000.',
      token: demoClaudeTokenId,
    ),
    entry(
      6,
      const Duration(minutes: 35),
      demoCodex,
      AgentAction.suggested,
      'suggestion',
      'demo-lower-lr',
      'Suggested Learning rate 5e-4 (cosine), Batch size 40 in neural-operators',
      token: demoCodexTokenId,
    ),
    entry(
      5,
      const Duration(hours: 1, minutes: 10),
      demoClaude,
      AgentAction.suggested,
      'suggestion',
      'demo-wider',
      'Suggested Width 128 in neural-operators',
      token: demoClaudeTokenId,
    ),
    entry(
      4,
      const Duration(hours: 1, minutes: 30),
      demoCodex,
      AgentAction.runNote,
      'run',
      'burgers-shock-fd',
      'Wrote on burgers-shock-fd: It blew up where the shock forms.',
      token: demoCodexTokenId,
    ),
    entry(
      3,
      const Duration(hours: 1, minutes: 47),
      demoClaude,
      AgentAction.runStarted,
      'run',
      'fno-navier-stokes',
      'Started run fno-navier-stokes in neural-operators',
    ),
    entry(
      2,
      const Duration(hours: 2, minutes: 15),
      demoCodex,
      AgentAction.runStarted,
      'run',
      'burgers-shock-fd',
      'Started simulation burgers-shock-fd in numerics',
    ),
    entry(
      1,
      const Duration(hours: 3),
      demoCodex,
      AgentAction.cardUpdated,
      'card',
      'demo-mesh',
      'Mesh convergence for the wake: added a note',
      token: demoCodexTokenId,
    ),
  ];
}

/// The demo's open suggested runs.
List<SuggestedRun> demoSuggestions(DateTime now) => [
  SuggestedRun(
    id: 'demo-wider',
    project: 'neural-operators',
    parent: 'fno-ns-m16-w64',
    changes: const {'Width': '128'},
    reason:
        'Width 32 → 64 lowered the error at both 8 and 16 modes. One more doubling should '
        'tell whether it keeps paying off; it fits on one A100.',
    createdAt: now.subtract(const Duration(hours: 1, minutes: 10)),
    tokenId: demoClaudeTokenId,
    agent: demoClaude,
  ),
  SuggestedRun(
    id: 'demo-lower-lr',
    project: 'neural-operators',
    parent: 'fno-navier-stokes',
    changes: const {'Learning rate': '5e-4 (cosine)', 'Batch size': '40'},
    reason:
        'The loss is noisy late in training: a cosine schedule from a lower rate may settle it.',
    createdAt: now.subtract(const Duration(minutes: 35)),
    tokenId: demoCodexTokenId,
    agent: demoCodex,
  ),
];

/// What the server would say a demo run's monitoring is missing (a few of
/// the server's checks, worst first).
List<RunCheck> mockChecks(Run run, Map<String, MetricSeries> metrics) {
  if (run.status == RunStatus.queued) return const [];
  final training = !run.isSimulation;
  final names = metrics.keys.toSet();
  final checks = <RunCheck>[
    if (training && run.totalSteps == 0 && run.totalEpochs == 0)
      const RunCheck(
        id: 'total-steps',
        level: CheckLevel.warning,
        title: 'No total number of steps',
        detail:
            "Without it the app can't show progress, the time left or whether it will finish "
            'before its time limit.',
        fix: 'Pass total_steps= (or total_epochs=) to soliton.init().',
      ),
    if (!training && (run.simulation?.tEnd ?? 0) <= 0 && run.totalSteps == 0)
      const RunCheck(
        id: 't-end',
        level: CheckLevel.warning,
        title: 'No end time',
        detail:
            "Without t_end (or max_iterations for a steady solve) the app can't show progress "
            'or the time left.',
        fix: 'Pass t_end= (or max_iterations=) to soliton.simulate().',
      ),
    if (training &&
        names.contains(MetricKeys.trainLoss) &&
        !names.any((n) => n.startsWith('val/')) &&
        run.status != RunStatus.live)
      const RunCheck(
        id: 'validation',
        level: CheckLevel.info,
        title: 'No validation metric',
        detail:
            'Runs are compared, ordered and judged in the family tree by val/rel_l2 or val/loss '
            'when they log one.',
        fix: 'Evaluate every few hundred steps and log "val/loss" (or "val/rel_l2").',
      ),
    if (training && run.parameterCount == 0)
      const RunCheck(
        id: 'model',
        level: CheckLevel.info,
        title: "The model isn't described",
        detail:
            "The Overview's network diagram, the parameter count and the farm's animal size need "
            'it.',
        fix:
            'Call run.watch(model) or run.describe_model(model) (PyTorch), or pass parameters= '
            'to soliton.init().',
      ),
    if (run.system != null && run.system!.repro == null)
      const RunCheck(
        id: 'repro',
        level: CheckLevel.info,
        title: 'Nothing recorded to rerun it',
        detail:
            'Reproduce (commit, command, job script, packages) is empty: an older logger, or '
            'SOLITON_CAPTURE_CODE=0.',
        fix: 'Update the logger, and leave SOLITON_CAPTURE_CODE unset.',
      ),
    if (run.system?.repro?.changedFiles case final count? when count > 0)
      RunCheck(
        id: 'dirty',
        level: CheckLevel.info,
        title: 'Uncommitted changes',
        detail:
            'It ran with $count changed file${count == 1 ? '' : 's'} not in its commit, so the '
            "commit alone won't rerun it.",
        fix: 'Commit before long jobs.',
      ),
    if (training && !run.hyperparameters.containsKey('Training samples'))
      const RunCheck(
        id: 'samples',
        level: CheckLevel.info,
        title: 'No number of training samples',
        detail: 'Listed first among the settings, and used to compare runs on different data.',
        fix: 'Pass train_samples= (and val_samples=) to soliton.init().',
      ),
  ];
  return [
    ...checks.where((c) => c.level == CheckLevel.warning),
    ...checks.where((c) => c.level == CheckLevel.info),
  ];
}
