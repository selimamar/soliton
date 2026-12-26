import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/agent_providers.dart';
import '../../models/metric_series.dart';
import '../../models/run.dart';
import '../../models/run_insights.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/agent_badge.dart';
import 'overview_data.dart';
import 'suggestion_sheet.dart';

/// How a run did against the run it grew from.
enum TreeOutcome {
  /// No earlier run with settings close enough: a new start.
  first,
  better,
  worse,
  crashed,

  /// Its result or its parent's isn't known (none logged, or still live).
  unknown,
}

/// A run in a [RunTree]: where it hangs and what changed from its parent.
class TreeNode {
  const TreeNode({
    required this.run,
    required this.parent,
    required this.changes,
    required this.value,
    required this.outcome,
    required this.column,
    required this.parentRow,
  });

  final Run run;
  final Run? parent;

  /// What changed from [parent]: "Width 32 → 64", "Dropout 0.1" (added),
  /// "no Dropout" (removed).
  final List<String> changes;

  /// Its lowest value of the tree's metric; null if it logged none.
  final double? value;
  final TreeOutcome outcome;

  /// How far right it is drawn: one more at each fork.
  final int column;

  /// The row of [parent] in [RunTree.rows]; null for a first run.
  final int? parentRow;
}

/// A run an agent suggests, in a [RunTree]: under the run it starts from
/// (one column right), or a new start when that run isn't in the tree.
class TreeSuggestion {
  const TreeSuggestion({
    required this.placed,
    required this.parent,
    required this.changes,
    required this.column,
    required this.parentRow,
  });

  final PlacedSuggestion placed;

  /// The run it starts from, if it is in the tree.
  final Run? parent;

  /// What it would change: "Width 64 → 128" against [parent]'s settings.
  final List<String> changes;
  final int column;

  /// The row of [parent] in [RunTree.rows]; null for a new start.
  final int? parentRow;
}

/// A project's runs as a family tree: each run hangs under the earlier run
/// whose settings (hyperparameters) are closest, ties going to the latest;
/// with more than half its settings different from every earlier run, it
/// starts a tree of its own. Runs logged no parent, so this is a guess from
/// the settings, which is usually how one run grows from another.
class RunTree {
  const RunTree._(this.rows, this.metric, this.best, this.suggestions);

  /// [runs] of one project. [metric] judges better and worse (lower is
  /// better); [metrics]: each run's latest and lowest values;
  /// [suggestions]: runs agents suggest for it (see [TreeSuggestion]);
  /// [links]: those of [runs], if known already.
  factory RunTree.of(
    List<Run> runs, {
    RunLinks? links,
    String? metric,
    Map<String, Map<String, LatestMetric>> metrics = const {},
    List<PlacedSuggestion> suggestions = const [],
  }) {
    final byStart = [
      for (final r in runs)
        if (r.status != RunStatus.queued) r,
    ]..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    double? valueOf(Run r) {
      if (metric == null) return null;
      final m = metrics[r.id]?[metric];
      final v = m?.min ?? m?.latest;
      return v != null && v.isFinite ? v : null;
    }

    final parents = (links ?? RunLinks.of(runs)).parents;
    final byId = {for (final r in byStart) r.id: r};
    final parentOf = <Run, Run?>{};
    final children = <Run, List<Run>>{};
    for (final r in byStart) {
      final parent = byId[parents[r.id]];
      parentOf[r] = parent;
      if (parent != null) (children[parent] ??= []).add(r);
    }

    // Depth first, each family in the order it started; a run's only child
    // continues its line, and several children each fork one column right.
    final rows = <TreeNode>[];
    final rowOf = <Run, int>{};
    void visit(Run r, int column) {
      final parent = parentOf[r];
      final value = valueOf(r);
      final parentValue = parent == null ? null : valueOf(parent);
      final outcome = r.status == RunStatus.crashed
          ? TreeOutcome.crashed
          : parent == null
          ? TreeOutcome.first
          : value == null || parentValue == null
          ? TreeOutcome.unknown
          : value < parentValue
          ? TreeOutcome.better
          : TreeOutcome.worse;
      rowOf[r] = rows.length;
      rows.add(
        TreeNode(
          run: r,
          parent: parent,
          changes: parent == null
              ? const []
              : settingsChanges(parent.hyperparameters, r.hyperparameters),
          value: value,
          outcome: outcome,
          column: column,
          parentRow: parent == null ? null : rowOf[parent],
        ),
      );
      final kids = children[r] ?? const [];
      for (final kid in kids) {
        visit(kid, kids.length == 1 ? column : column + 1);
      }
    }

    for (final r in byStart) {
      if (parentOf[r] == null) visit(r, 0);
    }

    TreeNode? best;
    for (final node in rows) {
      if (node.value case final v? when best == null || v < best.value!) best = node;
    }

    final suggested = [
      for (final placed in suggestions)
        if (byStart.where((r) => r.id == placed.parentId).firstOrNull case final parent)
          TreeSuggestion(
            placed: placed,
            parent: parent,
            changes: placed.suggestion.changeLabels(parent?.hyperparameters ?? const {}),
            column: parent == null ? 0 : rows[rowOf[parent]!].column + 1,
            parentRow: parent == null ? null : rowOf[parent],
          ),
    ];
    return RunTree._(List.unmodifiable(rows), metric, best?.run, List.unmodifiable(suggested));
  }

  /// In drawing order: depth first, oldest family first.
  final List<TreeNode> rows;

  /// What better and worse are judged by; null if the runs logged none of
  /// [progressMetrics].
  final String? metric;

  /// The run with the lowest [metric].
  final Run? best;

  /// Runs agents suggest, each under the run it starts from.
  final List<TreeSuggestion> suggestions;
}

/// Which run each run of a project grew from: the earlier one with the
/// closest settings (the latest of those as close), unless more than half
/// of them differ. Compares every pair of runs, so the slow part of a
/// [RunTree].
class RunLinks {
  RunLinks._(this._runs, this.parents);

  factory RunLinks.of(List<Run> runs) {
    final byStart = _started(runs).toList()..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    final parents = <String, String>{};
    for (final (i, r) in byStart.indexed) {
      Run? parent;
      var closest = 0;
      for (final earlier in byStart.take(i)) {
        final d = settingsDistance(
          earlier.hyperparameters,
          r.hyperparameters,
          atMost: parent == null ? null : closest,
        );
        if (parent == null || d <= closest) (parent, closest) = (earlier, d);
      }
      if (parent == null) continue;
      final keys = {...parent.hyperparameters.keys, ...r.hyperparameters.keys}.length;
      if (keys > 0 && closest * 2 <= keys) parents[r.id] = parent.id;
    }
    return RunLinks._({
      for (final r in byStart) r.id: (r.startedAt, r.hyperparameters),
    }, Map.unmodifiable(parents));
  }

  static Iterable<Run> _started(List<Run> runs) => runs.where((r) => r.status != RunStatus.queued);

  /// What the links came from.
  final Map<String, (DateTime, Map<String, String>)> _runs;

  /// By run id, its parent's; none for a first run.
  final Map<String, String> parents;

  /// Whether these are the links of [runs] too: the same ones, started at
  /// the same times with the same settings.
  bool fits(List<Run> runs) {
    var count = 0;
    for (final r in _started(runs)) {
      final seen = _runs[r.id];
      if (seen == null || seen.$1 != r.startedAt || !mapEquals(seen.$2, r.hyperparameters)) {
        return false;
      }
      count++;
    }
    return count == _runs.length;
  }
}

/// How many settings differ between [a] and [b]; one only one of them has
/// counts.
/// Past [atMost], it stops counting (and returns some larger number).
int settingsDistance(Map<String, String> a, Map<String, String> b, {int? atMost}) {
  var differ = 0;
  for (final MapEntry(:key, :value) in a.entries) {
    if (b[key] != value && ++differ > (atMost ?? differ)) return differ;
  }
  for (final key in b.keys) {
    if (!a.containsKey(key) && ++differ > (atMost ?? differ)) return differ;
  }
  return differ;
}

/// What changed from [before] to [after], in [after]'s order, then what it
/// dropped: "Width 32 → 64", "Dropout 0.1", "no Dropout".
List<String> settingsChanges(Map<String, String> before, Map<String, String> after) => [
  for (final MapEntry(:key, :value) in after.entries)
    if (!before.containsKey(key))
      '$key $value'
    else if (before[key] != value)
      '$key ${before[key]} → $value',
  for (final key in before.keys)
    if (!after.containsKey(key)) 'no $key',
];

/// "How you got here": the family tree ([RunTree]) of one project's runs at
/// a time, picked with chips (projects with at least two runs, or a run
/// agents suggest to follow, most compute first). The first rows show; the
/// rest behind "Show all". Runs agents suggest show dashed under the run
/// they start from; tapped, one can be sent to an agent or dismissed.
class RunTreeBoard extends StatefulWidget {
  const RunTreeBoard({
    super.key,
    required this.projects,
    required this.metrics,
    required this.onOpen,
    this.suggestions = const [],
  });

  final List<ProjectOverview> projects;
  final Map<String, Map<String, LatestMetric>> metrics;
  final void Function(Run run) onOpen;

  /// Open suggested runs, of every project.
  final List<PlacedSuggestion> suggestions;

  /// Those of [project]: from one of its runs, or new starts in it.
  static List<PlacedSuggestion> suggestionsFor(
    ProjectOverview project,
    List<PlacedSuggestion> suggestions,
  ) {
    final ids = {for (final r in project.runs) r.id};
    return [
      for (final s in suggestions)
        if (ids.contains(s.parentId) || s.suggestion.project == project.project) s,
    ];
  }

  static const shown = 10;

  @override
  State<RunTreeBoard> createState() => _RunTreeBoardState();
}

class _RunTreeBoardState extends State<RunTreeBoard> {
  String? _project;

  /// Kept from one live update to the next: hundreds of runs take a while
  /// to link, and their settings rarely change.
  RunLinks? _links;
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final families = [
      for (final p in widget.projects)
        if (p.runs.length >= 2 ||
            (p.runs.isNotEmpty && RunTreeBoard.suggestionsFor(p, widget.suggestions).isNotEmpty))
          p,
    ];
    if (families.isEmpty) {
      return Text(
        'No project has two runs in this period yet. Give runs that belong together the '
        'same project to see how each grew from the last.',
        style: muted,
      );
    }
    final project = families.firstWhere((p) => p.project == _project, orElse: () => families.first);
    final known = _links;
    final links = known != null && known.fits(project.runs)
        ? known
        : _links = RunLinks.of(project.runs);
    final tree = RunTree.of(
      project.runs,
      links: links,
      metric: project.metric,
      metrics: widget.metrics,
      suggestions: RunTreeBoard.suggestionsFor(project, widget.suggestions),
    );
    final rows = _all ? tree.rows : tree.rows.take(RunTreeBoard.shown).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (families.length > 1)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final p in families)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(p.label),
                      selected: p == project,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() {
                        _project = p.project;
                        _all = false;
                      }),
                    ),
                  ),
              ],
            ),
          ),
        const SizedBox(height: 8),
        Text(
          'Each run hangs under the earlier run with the closest settings; under its '
          'name, what changed. '
          '${tree.metric == null ? 'No ${progressMetrics.join(', ')} logged to judge by.' : 'Judged by the lowest ${tree.metric}.'}'
          '${tree.suggestions.isEmpty ? '' : ' Dashed: runs agents suggest; tap one to send it to an agent.'}',
          style: muted,
        ),
        const SizedBox(height: 6),
        _TreeLegend(suggested: tree.suggestions.isNotEmpty),
        const SizedBox(height: 6),
        _TreeRows(
          tree: tree,
          rows: rows,
          onOpen: widget.onOpen,
          onSuggestion: (s) => showSuggestionSheet(context, s),
        ),
        if (rows.length < tree.rows.length)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => setState(() => _all = true),
              child: Text('Show all ${tree.rows.length} runs'),
            ),
          ),
      ],
    );
  }
}

/// The colours of a tree's dots.
class TreeColors {
  TreeColors(ColorScheme scheme)
    // Teal, not the app's crimson, so it never reads as a crash.
    : better = ChartColors.accuracy,
      worse = scheme.outline,
      crashed = scheme.error,
      first = scheme.onSurfaceVariant,
      line = scheme.outline.withValues(alpha: 0.6),
      suggested = scheme.outline,
      surface = scheme.surface,
      best = scheme.onSurface;

  final Color better;
  final Color worse;
  final Color crashed;
  final Color first;
  final Color line;

  /// A suggested run's dashed line and ring.
  final Color suggested;
  final Color surface;
  final Color best;
}

/// Where a tree's lines and dots go: rows of [rowHeight], a column every
/// [columnWidth], at most [maxColumns] (deeper forks stay in the last).
/// Each suggested run comes right under the run it starts from; new starts
/// at the end; those under a run not shown (behind "Show all") not at all.
class TreeLayout {
  factory TreeLayout(List<TreeNode> rows, {List<TreeSuggestion> suggestions = const []}) {
    final order = <Object>[];
    final runAt = <int>[];
    final suggestionAt = List.filled(suggestions.length, -1);
    void addSuggestions(bool Function(TreeSuggestion s) here) {
      for (final (j, s) in suggestions.indexed) {
        if (here(s)) {
          suggestionAt[j] = order.length;
          order.add(s);
        }
      }
    }

    for (final (i, node) in rows.indexed) {
      runAt.add(order.length);
      order.add(node);
      addSuggestions((s) => s.parentRow == i);
    }
    addSuggestions((s) => s.parentRow == null);
    return TreeLayout._(rows, suggestions, List.unmodifiable(order), runAt, suggestionAt);
  }

  const TreeLayout._(this.rows, this.suggestions, this.order, this._runAt, this._suggestionAt);

  final List<TreeNode> rows;
  final List<TreeSuggestion> suggestions;

  /// What each line shows, top to bottom: a [TreeNode] or a [TreeSuggestion].
  final List<Object> order;

  final List<int> _runAt;
  final List<int> _suggestionAt;

  static const rowHeight = 50.0;
  static const columnWidth = 14.0;
  static const maxColumns = 6;

  int columnOf(TreeNode node) => math.min(node.column, maxColumns - 1);

  int _columnAt(Object entry) => switch (entry) {
    final TreeNode node => columnOf(node),
    final TreeSuggestion s => math.min(s.column, maxColumns - 1),
    _ => 0,
  };

  int get columns => order.isEmpty ? 1 : order.map(_columnAt).reduce(math.max) + 1;

  double get gutter => columns * columnWidth + 6;

  Offset _at(int column, int line) =>
      Offset((column + 0.5) * columnWidth, (line + 0.5) * rowHeight);

  /// The dot of [rows]' [row].
  Offset dotOf(int row) => _at(columnOf(rows[row]), _runAt[row]);

  /// The dot of [suggestions]' [index]; null when it isn't shown.
  Offset? suggestionDotOf(int index) =>
      _suggestionAt[index] < 0 ? null : _at(_columnAt(suggestions[index]), _suggestionAt[index]);
}

class _TreeRows extends StatelessWidget {
  const _TreeRows({
    required this.tree,
    required this.rows,
    required this.onOpen,
    required this.onSuggestion,
  });

  final RunTree tree;
  final List<TreeNode> rows;
  final void Function(Run run) onOpen;
  final void Function(TreeSuggestion suggestion) onSuggestion;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    final layout = TreeLayout(rows, suggestions: tree.suggestions);
    String format(double v) =>
        tree.metric == MetricKeys.relL2 ? formatRelativeError(v) : formatMetric(v);
    return Stack(
      children: [
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: layout.gutter,
          child: ExcludeSemantics(
            child: CustomPaint(
              painter: _TreePainter(layout: layout, best: tree.best, colors: TreeColors(scheme)),
            ),
          ),
        ),
        Column(
          children: [
            for (final entry in layout.order)
              if (entry is TreeSuggestion)
                _SuggestionRow(
                  suggestion: entry,
                  gutter: layout.gutter,
                  onTap: () => onSuggestion(entry),
                )
              else if (entry is TreeNode)
                Builder(
                  builder: (context) {
                    final node = entry;
                    final isBest = node.run == tree.best;
                    final parentValue = node.parent == null
                        ? null
                        : rows.where((n) => n.run == node.parent).firstOrNull?.value;
                    final delta = switch ((node.value, parentValue)) {
                      (final v?, final p?) when p > 0 && node.outcome != TreeOutcome.crashed =>
                        '${v < p ? '↓' : '↑'} ${((v - p).abs() / p * 100).round()}%',
                      _ => null,
                    };
                    final change = node.parent == null
                        ? node.run == rows.first.run
                              ? 'first run'
                              : 'new setup'
                        : node.changes.isEmpty
                        ? 'same settings'
                        : node.changes.first +
                              (node.changes.length > 1 ? ' · +${node.changes.length - 1}' : '');
                    final value = node.outcome == TreeOutcome.crashed
                        ? 'crashed'
                        : node.value == null
                        ? (node.run.status == RunStatus.live ? 'live' : '—')
                        : format(node.value!);
                    return MergeSemantics(
                      child: Semantics(
                        button: true,
                        label:
                            '${node.run.name}${isBest ? ', best' : ''}, $value. '
                            '${node.parent == null ? change : 'From ${node.parent!.name}: ${node.changes.join(', ')}'}'
                            '${delta == null ? '' : ', $delta'}',
                        child: ExcludeSemantics(
                          child: InkWell(
                            onTap: () => onOpen(node.run),
                            child: SizedBox(
                              height: TreeLayout.rowHeight,
                              child: Padding(
                                padding: EdgeInsets.only(left: layout.gutter + 4),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            node.run.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodyMedium?.copyWith(
                                              fontWeight: isBest
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          isBest ? 'best · $value' : value,
                                          style: theme.textTheme.bodySmall?.copyWith(
                                            fontWeight: FontWeight.w600,
                                            fontFeatures: AppText.tabular,
                                            color: node.outcome == TreeOutcome.crashed
                                                ? scheme.error
                                                : null,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 2),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            change,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: muted,
                                          ),
                                        ),
                                        if (delta != null) ...[
                                          const SizedBox(width: 8),
                                          Text(
                                            delta,
                                            style: muted?.copyWith(fontFeatures: AppText.tabular),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
          ],
        ),
      ],
    );
  }
}

class _TreePainter extends CustomPainter {
  _TreePainter({required this.layout, required this.best, required this.colors});

  final TreeLayout layout;
  final Run? best;
  final TreeColors colors;

  static const dot = 4.5;
  static const bestDot = 6.0;

  @override
  void paint(Canvas canvas, Size size) {
    final rows = layout.rows;
    final line = Paint()
      ..color = colors.line
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    for (final (i, node) in rows.indexed) {
      final from = node.parentRow;
      if (from == null || from >= rows.length) continue;
      final a = layout.dotOf(from), b = layout.dotOf(i);
      final path = Path()..moveTo(a.dx, a.dy);
      if (a.dx == b.dx) {
        path.lineTo(b.dx, b.dy);
      } else {
        // Down the parent's column, then round the corner to the child.
        const r = 6.0;
        path
          ..lineTo(a.dx, b.dy - r)
          ..quadraticBezierTo(a.dx, b.dy, a.dx + r * (b.dx > a.dx ? 1 : -1), b.dy)
          ..lineTo(b.dx, b.dy);
      }
      canvas.drawPath(path, line);
    }

    // Suggested runs: dashed, from the run they start from.
    final faint = Paint()
      ..color = colors.suggested
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    final suggested = <Offset>[];
    for (final (j, s) in layout.suggestions.indexed) {
      final b = layout.suggestionDotOf(j);
      if (b == null) continue;
      suggested.add(b);
      final from = s.parentRow;
      if (from == null || from >= rows.length) continue;
      final a = layout.dotOf(from);
      _dash(canvas, a, Offset(a.dx, b.dy), faint);
      _dash(canvas, Offset(a.dx, b.dy), b, faint);
    }

    for (final (i, node) in rows.indexed) {
      final c = layout.dotOf(i);
      final isBest = node.run == best;
      final radius = isBest ? bestDot : dot;
      final color = switch (node.outcome) {
        TreeOutcome.better => colors.better,
        TreeOutcome.crashed => colors.crashed,
        TreeOutcome.first => colors.first,
        TreeOutcome.worse || TreeOutcome.unknown => colors.worse,
      };
      final hollow = node.outcome == TreeOutcome.worse || node.outcome == TreeOutcome.unknown;
      // A ring of the surface keeps the dot clear of the lines.
      canvas.drawCircle(c, radius + 2, Paint()..color = colors.surface);
      canvas.drawCircle(c, radius, Paint()..color = hollow ? colors.surface : color);
      if (hollow) {
        canvas.drawCircle(
          c,
          radius - 0.75,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..color = color,
        );
      }
      if (isBest) {
        canvas.drawCircle(
          c,
          radius + 2.5,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..color = colors.best,
        );
      }
      if (node.run.status == RunStatus.live) {
        canvas.drawCircle(c, 1.8, Paint()..color = hollow ? color : colors.surface);
      }
    }

    // A suggested run's dot: a dashed ring, nothing has run yet.
    for (final c in suggested) {
      canvas.drawCircle(c, dot + 2, Paint()..color = colors.surface);
      const dashes = 8;
      for (var k = 0; k < dashes; k++) {
        canvas.drawArc(
          Rect.fromCircle(center: c, radius: dot - 0.25),
          k * 2 * math.pi / dashes,
          math.pi / dashes,
          false,
          faint,
        );
      }
    }
  }

  /// A dashed straight line from [a] to [b].
  static void _dash(Canvas canvas, Offset a, Offset b, Paint paint) {
    const on = 3.0, off = 3.0;
    final length = (b - a).distance;
    if (length == 0) return;
    final step = (b - a) / length;
    for (var t = 0.0; t < length; t += on + off) {
      canvas.drawLine(a + step * t, a + step * math.min(t + on, length), paint);
    }
  }

  @override
  bool shouldRepaint(_TreePainter old) =>
      old.layout.rows != layout.rows ||
      old.layout.suggestions != layout.suggestions ||
      old.best != best ||
      old.colors.line != colors.line;
}

class _TreeLegend extends StatelessWidget {
  const _TreeLegend({this.suggested = false});

  /// Whether the tree shows suggested runs.
  final bool suggested;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = TreeColors(scheme);
    final style = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    Widget item(Widget mark, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        mark,
        const SizedBox(width: 4),
        Text(label, style: style),
      ],
    );
    Widget dot(Color color, {bool hollow = false}) => Container(
      width: 9,
      height: 9,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: hollow ? null : color,
        border: hollow ? Border.all(color: color, width: 1.5) : null,
      ),
    );
    return ExcludeSemantics(
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        children: [
          item(dot(colors.better), 'Better than its parent'),
          item(dot(colors.worse, hollow: true), 'No better'),
          item(dot(colors.crashed), 'Crashed'),
          item(
            Container(
              width: 11,
              height: 11,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: colors.best, width: 1.5),
              ),
            ),
            'Best',
          ),
          if (suggested)
            item(
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: colors.suggested, width: 1),
                ),
              ),
              'Suggested',
            ),
        ],
      ),
    );
  }
}

/// A run an agent suggests, as a row of the tree: faded, with what it
/// would change and the agent's badge.
class _SuggestionRow extends StatelessWidget {
  const _SuggestionRow({required this.suggestion, required this.gutter, required this.onTap});

  final TreeSuggestion suggestion;
  final double gutter;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    final changes = suggestion.changes;
    final what = changes.isEmpty
        ? 'same settings'
        : changes.first + (changes.length > 1 ? ' · +${changes.length - 1}' : '');
    final from = switch (suggestion.parent) {
      final parent? => 'from ${parent.name}',
      null => 'new start',
    };
    final agent = suggestion.placed.suggestion.agent;
    return MergeSemantics(
      child: Semantics(
        button: true,
        label: 'Suggested by ${agent.label}, $from: ${changes.join(', ')}',
        child: ExcludeSemantics(
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              height: TreeLayout.rowHeight,
              child: Padding(
                padding: EdgeInsets.only(left: gutter + 4),
                child: Opacity(
                  opacity: 0.75,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              what,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontStyle: FontStyle.italic,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(child: AgentBadge(agent, tooltip: '')),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'suggested, $from',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
