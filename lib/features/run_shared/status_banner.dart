import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../models/run.dart';
import '../../models/run_cost.dart';
import '../../shared/clock.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/stat_tile.dart';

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
