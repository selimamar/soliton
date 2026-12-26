import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/providers.dart';
import '../../data/services/last_runs.dart';
import '../../models/run.dart';
import '../formatters.dart';
import 'async_value_view.dart';

/// A list of runs ([value], some of allRunsProvider's), with a spinner only
/// if the app never had it: until the server answers, those of the last list
/// it kept that are [among] these, under a line that says so.
class LastRunsView extends ConsumerWidget {
  const LastRunsView({super.key, required this.value, required this.among, required this.data});

  final AsyncValue<List<Run>> value;
  final bool Function(Run run) among;
  final Widget Function(List<Run> runs) data;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // A live update refreshes the list in place; it is only waited for the
    // first time, and when the list itself is replaced (another server).
    final replaced = ref.watch(allRunsProvider).isReloading;
    final waiting = value.isLoading && (!value.hasValue || replaced);
    final last = waiting ? ref.watch(lastRunsProvider) : null;
    // While it is read for another server, it still has the one before's.
    final kept = last == null || last.isLoading ? null : last.value;
    final runs = [...?kept?.runs.where(among)];
    final shown = runs.isEmpty ? null : kept;
    return Column(
      children: [
        // Always there, so that the list keeps its place when this goes.
        shown == null ? const SizedBox.shrink() : _Updating(since: shown.savedAt),
        Expanded(
          child: AsyncValueView(
            value: shown == null ? value : AsyncData(runs),
            keepDataWhileReloading: !replaced,
            onRetry: () => ref.invalidate(allRunsProvider),
            data: data,
          ),
        ),
      ],
    );
  }
}

class _Updating extends StatelessWidget {
  const _Updating({required this.since});

  final DateTime since;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        const LinearProgressIndicator(minHeight: 2),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
          child: Text(
            'Updating the list, last seen ${formatTimeAgo(since)}…',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}
