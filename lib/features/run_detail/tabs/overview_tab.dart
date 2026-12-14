import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../data/providers.dart';
import '../../../models/metric_series.dart';
import '../../../app/routes.dart';
import '../../../app/theme.dart';
import '../../../models/run.dart';
import '../../../models/run_cost.dart';
import '../../../shared/clock.dart';
import '../../../shared/formatters.dart';
import '../../../shared/widgets/key_value_row.dart';
import '../../../shared/widgets/loss_change.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../shared/widgets/spaced_list_view.dart';
import '../../../shared/widgets/sparkline.dart';
import '../../../shared/widgets/stat_tile.dart';
import '../../../shared/widgets/style_decor.dart';
import '../widgets/agent_cards.dart';
import '../widgets/architecture_tree.dart';
import '../widgets/health_card.dart';
import '../widgets/network_diagram.dart';
import '../widgets/run_notes_card.dart';
import '../widgets/job_times.dart';
import '../widgets/jobs_card.dart';
import '../widgets/output_card.dart';
import '../widgets/queue_card.dart';
import '../widgets/resources_card.dart';
import '../widgets/stop_button.dart';

/// Key facts about a run: size, timing, progress, tags and notes,
/// hyperparameters and architecture.
class OverviewTab extends StatelessWidget {
  const OverviewTab({super.key, required this.run});

  final Run run;

  @override
  Widget build(BuildContext context) {
    // Still waiting for Slurm: nothing has run yet.
    if (run.status == RunStatus.queued) {
      return SpacedListView(
        children: [
          if (run.agent case final agent?) AgentStartedLine(agent: agent),
          QueueCard(run: run),
          RunNotesCard(run: run),
          if (AgentNotesCard.showsFor(run)) AgentNotesCard(run: run),
        ],
      );
    }
    return SpacedListView(
      children: [
        if (run.agent case final agent?) AgentStartedLine(agent: agent),
        if (run.statusMessage case final message?)
          StatusBanner(message: message, isError: run.status == RunStatus.crashed),
        if (run.stopRequestedAt != null && run.status == RunStatus.live)
          StopRequestedBanner(run: run),
        // A crashed run's traceback first: it's why it stopped.
        if (run.status == RunStatus.crashed) OutputCard(run: run),
        // What went wrong in training, before it shows in the numbers below.
        if (HealthCard.showsFor(run)) HealthCard(run: run),
        if (thinnedNote(run) case final note?) StatusBanner(message: note, isError: false),
        if (run.latestLoss != null) _LossHero(run: run),
        // Ink says the progress in the loss sentence instead.
        if (AppTheme.styleOf(context) != AppStyle.ink || run.latestLoss == null)
          _ProgressStrip(run: run),
        if (JobTimes.showsFor(run)) JobTimes(run: run),
        if (ResourcesCard.showsFor(run)) ResourcesCard(run: run),
        if (JobsCard.showsFor(run)) JobsCard(run: run),
        _SpeedStrip(runId: run.id),
        if (HourlyPrice.of(run.system) case final price?) CostStrip(run: run, price: price),
        RunNotesCard(run: run),
        if (AgentNotesCard.showsFor(run)) AgentNotesCard(run: run),
        MonitoringCard(runId: run.id),
        if (run.status != RunStatus.crashed) OutputCard(run: run),
        if (run.datasets.isNotEmpty) _DatasetsCard(datasets: run.datasets),
        SectionCard(
          title: 'Hyperparameters',
          child: KeyValueGrid(entries: run.hyperparameters, caption: 'Settings of this run.'),
        ),
        SectionCard(
          title: switch (run.modelType) {
            final type? => 'Architecture · $type',
            null => 'Architecture',
          },
          trailing: run.parameterCount > 0
              ? Text('${formatCount(run.parameterCount)} params')
              : null,
          child: run.hasLayerTree
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _NetworkSection(run: run),
                    const SizedBox(height: 8),
                    ArchitectureTree(root: run.architecture),
                  ],
                )
              : _NoLayers(run: run),
        ),
      ],
    );
  }
}

/// How fast the model is per sample, and how much faster than the solver
/// it stands in for (`perf/inference_s`, `perf/solver_s`): only when the run
/// logs them.
class _SpeedStrip extends ConsumerWidget {
  const _SpeedStrip({required this.runId});

  final String runId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final metrics = ref.watch(runMetricsProvider(runId)).value;
    final inference = metrics?[MetricKeys.inferenceSeconds]?.latest;
    if (inference == null) return const SizedBox.shrink();
    final solver = metrics?[MetricKeys.solverSeconds]?.latest;
    final speedup = solver != null && inference > 0 ? solver / inference : null;
    return StatStrip(
      stats: [
        ('Model, per sample', formatSeconds(inference)),
        if (solver != null) ('Solver', formatSeconds(solver)),
        ('Speed-up', speedup == null ? 'Solver not logged' : '${formatCount(speedup)}× faster'),
      ],
    );
  }
}

/// Roughly what the run has cost, and will cost if it is still going, from
/// its machine's price per hour (see [HourlyPrice]). Rounded: it's an
/// estimate. Kept current by [clockProvider].
class CostStrip extends ConsumerWidget {
  const CostStrip({super.key, required this.run, required this.price});

  final Run run;
  final HourlyPrice price;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cost = estimateCost(run, ref.watch(clockProvider), price)!;
    final live = run.status == RunStatus.live;
    return StatStrip(
      stats: [
        (live ? 'Cost so far' : 'Cost', formatCost(cost.soFar)),
        if (cost.total case final total?) ('Expected total', formatCost(total)),
        ('Price', '${formatCost(price.dollars)}/h'),
      ],
      footer: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Text(
          'Estimated: run time × ${price.basis}.',
          style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// The datasets the run trains on, each opening its page in Data.
class _DatasetsCard extends StatelessWidget {
  const _DatasetsCard({required this.datasets});

  final List<String> datasets;

  @override
  Widget build(BuildContext context) {
    return SectionCard(
      title: 'Trained on',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final id in datasets)
            ActionChip(
              avatar: const Icon(Icons.storage_outlined, size: 16),
              label: Text(id),
              tooltip: 'Open dataset $id',
              onPressed: () => context.go(AppRoutes.dataset(id)),
            ),
        ],
      ),
    );
  }
}

/// The run's latest training loss, large, over its curve: whether the run
/// is healthy at a glance.
class _LossHero extends StatelessWidget {
  const _LossHero({required this.run});

  final Run run;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final style = AppTheme.styleOf(context);
    final crashed = run.status == RunStatus.crashed;
    final loss = formatMetric(run.latestLoss!);
    final curveColor = crashed
        ? scheme.error
        : (style == AppStyle.lab ? scheme.primary : scheme.onSurface);
    final dot = crashed ? null : run.status.color(scheme);

    // Ink: a sentence, then the curve as a captioned figure.
    if (style == AppStyle.ink) {
      return SectionCard(
        title: 'Training loss',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _LossSentence(run: run),
            const SizedBox(height: 12),
            FigureChart(
              values: run.lossPreview,
              color: crashed ? scheme.error : scheme.primary,
              lastStep: run.currentStep,
              semanticLabel: 'Figure 1, training loss curve, ${trendOf(run.lossPreview)}',
            ),
            const SizedBox(height: 6),
            Text.rich(
              const TextSpan(
                children: [
                  TextSpan(
                    text: 'Figure 1. ',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  TextSpan(text: 'Training loss against step.'),
                ],
              ),
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      );
    }

    final lab = style == AppStyle.lab;
    return SectionCard(
      title: lab ? 'Train loss · readout' : 'Training loss',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                loss,
                semanticsLabel: 'Training loss $loss',
                style: theme.textTheme.displaySmall?.copyWith(
                  fontFeatures: AppText.tabular,
                  color: crashed ? scheme.error : scheme.onSurface,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: LossChange(
                  run: run,
                  style: theme.textTheme.bodySmall,
                  suffix: ' over the last 10%',
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (lab)
            FigureChart(
              values: run.lossPreview,
              color: curveColor,
              endDotColor: dot,
              lastStep: run.currentStep,
              semanticLabel: 'Training loss curve, ${trendOf(run.lossPreview)}',
            )
          else
            Sparkline(
              values: run.lossPreview,
              color: curveColor,
              height: 64,
              strokeWidth: 2,
              endDotColor: dot,
              semanticLabel: 'Training loss curve, ${trendOf(run.lossPreview)}',
            ),
        ],
      ),
    );
  }
}

/// Ink: the loss and progress in a sentence, as a paper would put it, e.g.
/// "The loss is now 0.501, down 0.065 lately. Training is 42% done (epoch
/// 42 of 100, step 8,232 of 19,600); about 4h 25m remain." Kept current by
/// [clockProvider].
class _LossSentence extends ConsumerWidget {
  const _LossSentence({required this.run});

  final Run run;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final now = ref.watch(clockProvider);
    final loss = formatMetric(run.latestLoss!);
    final change = run.recentLossChange;
    final trend = change == null
        ? ''
        : ', ${change < 0 ? 'down' : 'up'} ${formatMetric(change.abs())} lately';
    final remaining = run.estimatedRemainingAt(now);
    final endedAt = run.endedAt;

    // "epoch 42 of 100", "epoch 42", or nothing for a run without epochs.
    final epoch = switch (run.totalEpochs) {
      > 0 => 'epoch ${run.currentEpoch} of ${run.totalEpochs}',
      _ when run.currentEpoch > 0 => 'epoch ${run.currentEpoch}',
      _ => null,
    };
    final step = run.totalSteps > 0
        ? 'step ${formatInt(run.currentStep)} of ${formatInt(run.totalSteps)}'
        : 'step ${formatInt(run.currentStep)}';
    final where = [?epoch, step].join(', ');
    final (before, after) = switch (run.status) {
      RunStatus.queued => ('The loss is ', '.'), // Not shown: nothing has run yet.
      RunStatus.live => (
        'The loss is now ',
        '$trend. ${run.hasEnd ? 'Training is ${formatPercent(run.progress)} done ($where)' : 'Training is at $where'}'
            '${remaining == null ? '' : '; about ${formatDuration(remaining)} remain'}.',
      ),
      RunStatus.finished => (
        'The final loss was ',
        '. Training finished${endedAt == null ? '' : ' ${formatTimeAgo(endedAt, now: now)}'} '
            'after ${run.currentEpoch > 0 ? '${run.currentEpoch} epochs (${formatInt(run.currentStep)} steps)' : '${formatInt(run.currentStep)} steps'}.',
      ),
      RunStatus.crashed => (
        'The loss reached ',
        ' before the run crashed at step ${formatInt(run.currentStep)}'
            '${epoch == null ? '' : ' ($epoch)'}.',
      ),
    };

    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: before),
          TextSpan(
            text: loss,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          TextSpan(text: after),
        ],
      ),
      style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
    );
  }
}

/// In place of the layers, when they weren't recorded: what was, and what
/// records them.
class _NoLayers extends StatelessWidget {
  const _NoLayers({required this.run});

  final Run run;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      run.parameterCount > 0
          ? 'Only the parameter count was recorded. run.describe_model(model) also records '
                'the layers, and run.watch(model) the network diagram and layer statistics.'
          : 'No model was recorded. run.describe_model(model) records its layers and '
                'parameters, run.watch(model) also the network diagram and layer statistics, '
                'and soliton.init(..., parameters=n) only the count.',
      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
    );
  }
}

/// The network diagram, or what it takes to get one.
class _NetworkSection extends StatelessWidget {
  const _NetworkSection({required this.run});

  final Run run;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final note = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final flow = run.flow;
    if (flow == null || !flow.layers.any((layer) => layer.isDrawn)) {
      return Text(
        'The network diagram appears once the model has run with run.watch(model).',
        style: note,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NetworkDiagram(flow: flow, tree: run.architecture),
        const SizedBox(height: 4),
        Text(
          'Layers in the order they run; numbers are output features or channels. '
          'Skip connections aren\'t shown. Hold or hover over a layer for details.',
          style: note,
        ),
      ],
    );
  }
}

/// Progress, epoch, elapsed and remaining (or ended) time in one strip,
/// with a progress line and the step count under it. Kept current by
/// [clockProvider].
class _ProgressStrip extends ConsumerWidget {
  const _ProgressStrip({required this.run});

  final Run run;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = AppTheme.styleOf(context);
    final lab = style == AppStyle.lab;
    final theme = Theme.of(context);
    final now = ref.watch(clockProvider);
    final remaining = run.estimatedRemainingAt(now);
    final endedAt = run.endedAt;
    // Lab shows times like a clock, 03:12:04.
    final time = lab ? _clock : formatDuration;

    final epoch = run.epochText;
    final ended = endedAt != null ? formatTimeAgo(endedAt, now: now) : null;
    return StatStrip(
      stats: [
        if (run.hasEnd)
          ('Progress', formatPercent(run.progress))
        else
          ('Step', formatInt(run.currentStep)),
        if (epoch != null) ('Epoch', epoch),
        ('Elapsed', time(run.elapsedAt(now))),
        if (remaining != null)
          (lab ? 'ETA' : 'Remaining', lab ? time(remaining) : '~${time(remaining)}')
        else if (ended != null || run.hasEnd)
          ('Ended', ended ?? '—'),
      ],
      // Without a total there is nothing to measure progress against.
      footer: !run.hasEnd
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (lab)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    child: BlockProgress(value: run.progress, label: 'Training progress'),
                  )
                else
                  LinearProgressIndicator(
                    value: run.progress,
                    minHeight: 2,
                    semanticsLabel: 'Training progress',
                    semanticsValue: formatPercent(run.progress),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                  child: Text(
                    'Step ${formatInt(run.currentStep)} of ${formatInt(run.totalSteps)}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      fontFeatures: AppText.tabular,
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

/// "03:12:04": hours, minutes and seconds, for Lab's readouts.
String _clock(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
}

class StatusBanner extends StatelessWidget {
  const StatusBanner({super.key, required this.message, required this.isError});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = isError ? scheme.errorContainer : scheme.secondaryContainer;
    final foreground = isError ? scheme.onErrorContainer : scheme.onSecondaryContainer;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(AppTheme.radiusOf(context)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(isError ? Icons.error_outline : Icons.info_outline, color: foreground),
          const SizedBox(width: 12),
          Expanded(
            child: Text(message, style: TextStyle(color: foreground)),
          ),
        ],
      ),
    );
  }
}

/// For a run thinned out on the server to save space: what it kept.
String? thinnedNote(Run run) => switch (run.thinnedAt) {
  null => null,
  final at =>
    'Thinned out on ${formatShortDate(at)} to save space: each curve keeps '
        '${formatInt(run.thinnedTo ?? 1000)} points, and each field and picture its latest snapshot.',
};
