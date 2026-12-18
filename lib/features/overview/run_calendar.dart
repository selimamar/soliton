import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../models/run.dart';
import '../../models/run_insights.dart';
import 'overview_charts.dart';
import 'overview_data.dart';
import 'recap.dart';

/// How much of the calendar shows at once.
enum CalendarView {
  week('Week'),
  month('Month'),
  year('Year');

  const CalendarView(this.label);

  final String label;
}

const _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];
const _weekdayNames = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

String _short(String name) => name.substring(0, 3);

/// "Dec 7 – 13, 2026", "Nov 30 – Dec 6, 2026", "Dec 28, 2026 – Jan 3, 2027".
String weekTitle(DateTime monday) {
  final sunday = DateTime(monday.year, monday.month, monday.day + 6);
  final from = '${_short(_monthNames[monday.month - 1])} ${monday.day}';
  if (monday.year != sunday.year) {
    return '$from, ${monday.year} – ${_short(_monthNames[sunday.month - 1])} ${sunday.day}, '
        '${sunday.year}';
  }
  final to = monday.month == sunday.month
      ? '${sunday.day}'
      : '${_short(_monthNames[sunday.month - 1])} ${sunday.day}';
  return '$from – $to, ${sunday.year}';
}

/// The Monday of [day]'s week.
DateTime mondayOf(DateTime day) => DateTime(day.year, day.month, day.day - (day.weekday - 1));

/// A calendar of the runs you started: a week as seven squares, a month as
/// a grid of them, or a year as one heatmap (a column per week, a square
/// per day). Darker days had more runs start; tap a day to list its runs.
/// Pages back and forth with the arrows; Today comes back. A week and a
/// month also get their recap ([RecapCard]), closed until tapped.
class RunCalendar extends StatefulWidget {
  const RunCalendar({
    super.key,
    required this.runs,
    required this.now,
    required this.onOpen,
    this.metrics = const {},
  });

  /// Every run; queued jobs, which haven't started, are left out.
  final List<Run> runs;
  final DateTime now;
  final void Function(Run run) onOpen;

  /// Each run's latest and lowest value of [progressMetrics], for the
  /// week's new best.
  final Map<String, Map<String, LatestMetric>> metrics;

  @override
  State<RunCalendar> createState() => _RunCalendarState();
}

class _RunCalendarState extends State<RunCalendar> {
  var _view = CalendarView.month;
  late DateTime _anchor = dayOf(widget.now);

  /// The day whose runs are listed; null: today, if it is in view.
  DateTime? _selected;

  DateTime get _today => dayOf(widget.now);

  void _move(int direction) => setState(() {
    _anchor = switch (_view) {
      CalendarView.week => DateTime(_anchor.year, _anchor.month, _anchor.day + 7 * direction),
      CalendarView.month => DateTime(_anchor.year, _anchor.month + direction, 1),
      CalendarView.year => DateTime(_anchor.year + direction, _anchor.month, 1),
    };
    _selected = null;
  });

  String get _title => switch (_view) {
    CalendarView.week => weekTitle(mondayOf(_anchor)),
    CalendarView.month => '${_monthNames[_anchor.month - 1]} ${_anchor.year}',
    CalendarView.year => '${_anchor.year}',
  };

  /// The recap of the week or month shown, with its heading; null for a
  /// year.
  (String, Recap)? _recap() {
    final monday = mondayOf(_anchor);
    final (heading, from, until) = switch (_view) {
      CalendarView.week => (
        'Your week',
        monday,
        DateTime(monday.year, monday.month, monday.day + 7),
      ),
      CalendarView.month => (
        'Your month',
        DateTime(_anchor.year, _anchor.month),
        DateTime(_anchor.year, _anchor.month + 1),
      ),
      CalendarView.year => (null, null, null),
    };
    if (heading == null || from == null || until == null) return null;
    return (
      heading,
      Recap.of(widget.runs, from: from, until: until, now: widget.now, metrics: widget.metrics),
    );
  }

  /// Whether [day] is in the week, month or year shown.
  bool _inView(DateTime day) => switch (_view) {
    CalendarView.week => mondayOf(day) == mondayOf(_anchor),
    CalendarView.month => day.year == _anchor.year && day.month == _anchor.month,
    CalendarView.year => day.year == _anchor.year,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final byDay = runsByDay(widget.runs);
    final picked = _selected ?? (_inView(_today) ? _today : null);
    void select(DateTime day) => setState(() => _selected = day);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            SegmentedButton<CalendarView>(
              segments: [
                for (final v in CalendarView.values) ButtonSegment(value: v, label: Text(v.label)),
              ],
              selected: {_view},
              showSelectedIcon: false,
              onSelectionChanged: (s) => setState(() {
                _view = s.first;
                // Keep the picked day, and show the period around it.
                if (_selected case final day?) _anchor = day;
              }),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.chevron_left),
                  tooltip: 'Previous ${_view.label.toLowerCase()}',
                  onPressed: () => _move(-1),
                ),
                TextButton(
                  onPressed: _inView(_today)
                      ? null
                      : () => setState(() {
                          _anchor = _today;
                          _selected = null;
                        }),
                  child: const Text('Today'),
                ),
                IconButton(
                  icon: const Icon(Icons.chevron_right),
                  tooltip: 'Next ${_view.label.toLowerCase()}',
                  onPressed: () => _move(1),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        Semantics(
          header: true,
          child: Text(
            _title,
            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(height: 12),
        switch (_view) {
          CalendarView.week => _WeekView(
            monday: mondayOf(_anchor),
            today: _today,
            byDay: byDay,
            picked: picked,
            onSelect: select,
          ),
          CalendarView.month => _MonthView(
            month: DateTime(_anchor.year, _anchor.month),
            today: _today,
            byDay: byDay,
            picked: picked,
            onSelect: select,
          ),
          CalendarView.year => YearHeatmap(
            year: _anchor.year,
            today: _today,
            byDay: byDay,
            picked: picked,
            onSelect: select,
          ),
        },
        const SizedBox(height: 12),
        _DayRuns(day: picked, runs: picked == null ? null : byDay[picked], onOpen: widget.onOpen),
        if (_recap() case (final heading, final recap)) ...[
          const SizedBox(height: 16),
          RecapCard(recap: recap, heading: heading, title: _title, onOpen: widget.onOpen),
        ],
      ],
    );
  }
}

/// The weekday initials over the columns of a week or month.
class _WeekdayHeader extends StatelessWidget {
  const _WeekdayHeader({this.dates});

  /// Each column's date, shown after the initial (a week); null: initials only.
  final List<DateTime>? dates;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ExcludeSemantics(
      child: Row(
        children: [
          for (final name in _weekdayNames)
            Expanded(
              child: Text(
                dates == null ? name.substring(0, 1) : _short(name),
                textAlign: TextAlign.center,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A week as seven squares side by side, Monday first.
class _WeekView extends StatelessWidget {
  const _WeekView({
    required this.monday,
    required this.today,
    required this.byDay,
    required this.picked,
    required this.onSelect,
  });

  final DateTime monday;
  final DateTime today;
  final Map<DateTime, List<Run>> byDay;
  final DateTime? picked;
  final ValueChanged<DateTime> onSelect;

  @override
  Widget build(BuildContext context) {
    final days = [for (var i = 0; i < 7; i++) DateTime(monday.year, monday.month, monday.day + i)];
    final most = days.map((d) => byDay[d]?.length ?? 0).reduce(math.max);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _WeekdayHeader(dates: days),
        const SizedBox(height: 4),
        Row(
          children: [
            for (final day in days)
              Expanded(
                child: _DayCell(
                  day: day,
                  count: byDay[day]?.length ?? 0,
                  most: most,
                  isToday: day == today,
                  isSelected: day == picked,
                  // The month too, on the first day and where a new one starts.
                  showMonth: day == days.first || day.day == 1,
                  height: 72,
                  onTap: () => onSelect(day),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// A month as a grid of squares, a row per week, Monday first.
class _MonthView extends StatelessWidget {
  const _MonthView({
    required this.month,
    required this.today,
    required this.byDay,
    required this.picked,
    required this.onSelect,
  });

  /// The first of the month.
  final DateTime month;
  final DateTime today;
  final Map<DateTime, List<Run>> byDay;
  final DateTime? picked;
  final ValueChanged<DateTime> onSelect;

  @override
  Widget build(BuildContext context) {
    final days = DateTime(month.year, month.month + 1, 0).day;
    final lead = month.weekday - 1;
    final rows = (lead + days + 6) ~/ 7;
    final most = [
      for (var d = 1; d <= days; d++) byDay[DateTime(month.year, month.month, d)]?.length ?? 0,
    ].reduce(math.max);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _WeekdayHeader(),
        const SizedBox(height: 4),
        for (var row = 0; row < rows; row++)
          Row(
            children: [
              for (var col = 0; col < 7; col++)
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final d = row * 7 + col - lead + 1;
                      if (d < 1 || d > days) return const SizedBox(height: 46);
                      final day = DateTime(month.year, month.month, d);
                      return _DayCell(
                        day: day,
                        count: byDay[day]?.length ?? 0,
                        most: most,
                        isToday: day == today,
                        isSelected: day == picked,
                        onTap: () => onSelect(day),
                      );
                    },
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

class _DayCell extends StatelessWidget {
  const _DayCell({
    required this.day,
    required this.count,
    required this.most,
    required this.isToday,
    required this.isSelected,
    required this.onTap,
    this.showMonth = false,
    this.height = 42,
  });

  final DateTime day;
  final int count;
  final int most;
  final bool isToday;
  final bool isSelected;
  final VoidCallback onTap;

  /// "Dec 7" rather than "7".
  final bool showMonth;
  final double height;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = count > 0 && count / most > 0.5;
    final ink = dark ? scheme.onPrimary : scheme.onSurface;
    final tall = height >= 60;
    return Semantics(
      button: true,
      selected: isSelected,
      label:
          '${_monthNames[day.month - 1]} ${day.day}${isToday ? ', today' : ''}: '
          '${_count(count)}',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Material(
            color: count > 0
                ? activityColor(scheme, count, most)
                : scheme.surfaceContainerHighest.withValues(alpha: 0.5),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
              side: isSelected
                  ? BorderSide(color: scheme.onSurface, width: 2)
                  : isToday
                  ? BorderSide(color: scheme.primary, width: 1.5)
                  : BorderSide.none,
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              // On a narrow square (a week on a phone), the day alone and "×8".
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final roomy = constraints.maxWidth >= 72;
                  return SizedBox(
                    height: height,
                    child: Stack(
                      children: [
                        Positioned(
                          left: 6,
                          top: 4,
                          right: 4,
                          child: Text(
                            showMonth && roomy
                                ? '${_short(_monthNames[day.month - 1])} ${day.day}'
                                : '${day.day}',
                            maxLines: 1,
                            overflow: TextOverflow.clip,
                            style: (tall ? theme.textTheme.titleSmall : theme.textTheme.labelMedium)
                                ?.copyWith(
                                  color: isToday && !dark ? scheme.primary : ink,
                                  fontWeight: isToday ? FontWeight.w700 : FontWeight.w500,
                                  fontFeatures: AppText.tabular,
                                ),
                          ),
                        ),
                        if (count > 0)
                          Positioned(
                            right: 6,
                            bottom: tall ? 6 : 3,
                            child: Text(
                              tall && roomy ? _count(count) : '×$count',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: ink,
                                fontFeatures: AppText.tabular,
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Where each day of a year goes in [YearHeatmap]: a column per week
/// (Monday on top), from the week of January 1 to that of December 31.
class YearHeatmapLayout {
  YearHeatmapLayout(this.year, double width)
    : first = DateTime(year),
      firstMonday = mondayOf(DateTime(year)) {
    final last = DateTime(year, 12, 31);
    weeks = _days(firstMonday, last) ~/ 7 + 1;
    cell = ((width + gap) / weeks - gap).clamp(minCell, maxCell);
    this.width = weeks * (cell + gap) - gap;
    height = 7 * (cell + gap) + monthsHeight;
  }

  static const gap = 2.0;
  static const minCell = 8.0;
  static const maxCell = 22.0;
  static const monthsHeight = 18.0;

  final int year;
  final DateTime first;
  final DateTime firstMonday;
  late final int weeks;
  late final double cell;

  /// May be wider than the space given (then it scrolls sideways).
  late final double width;
  late final double height;

  Rect rectOf(DateTime day) {
    final index = _days(firstMonday, day);
    return Rect.fromLTWH((index ~/ 7) * (cell + gap), (index % 7) * (cell + gap), cell, cell);
  }

  /// The day of [year] under [point], or null (a gap, a label, another year).
  DateTime? dayAt(Offset point) {
    if (point.dx < 0 || point.dy < 0) return null;
    final week = point.dx ~/ (cell + gap);
    final weekday = point.dy ~/ (cell + gap);
    if (week >= weeks || weekday >= 7) return null;
    final day = DateTime(firstMonday.year, firstMonday.month, firstMonday.day + week * 7 + weekday);
    return day.year == year ? day : null;
  }

  /// Whole days from [a] to [b] (local midnights), safe across clock changes.
  static int _days(DateTime a, DateTime b) =>
      DateTime.utc(b.year, b.month, b.day).difference(DateTime.utc(a.year, a.month, a.day)).inDays;
}

/// A year as one large heatmap: a column per week, a square per day,
/// darker the more runs started. Tap a day to list its runs. On a narrow
/// screen it scrolls sideways, starting at today (or the year's end).
class YearHeatmap extends StatefulWidget {
  const YearHeatmap({
    super.key,
    required this.year,
    required this.today,
    required this.byDay,
    required this.picked,
    required this.onSelect,
  });

  final int year;
  final DateTime today;
  final Map<DateTime, List<Run>> byDay;
  final DateTime? picked;
  final ValueChanged<DateTime> onSelect;

  @override
  State<YearHeatmap> createState() => _YearHeatmapState();
}

class _YearHeatmapState extends State<YearHeatmap> {
  final _scroll = ScrollController();

  /// The year whose first view has been scrolled to today: only once, so a
  /// rebuild (a tap on a day) doesn't snap back from January.
  int? _focusedYear;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    var most = 0;
    var total = 0;
    DateTime? busiest;
    for (final MapEntry(key: day, value: runs) in widget.byDay.entries) {
      if (day.year != widget.year) continue;
      total += runs.length;
      if (runs.length > most) (most, busiest) = (runs.length, day);
    }
    final label = total == 0
        ? 'No runs started in ${widget.year}.'
        : '${_count(total)} started in ${widget.year}; the busiest day, '
              '${_monthNames[busiest!.month - 1]} ${busiest.day}, had $most.';

    return Semantics(
      container: true,
      label: label,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final layout = YearHeatmapLayout(widget.year, constraints.maxWidth);
          final overflow = layout.width - constraints.maxWidth;
          if (overflow > 0 && _focusedYear != widget.year) {
            // Start with today (or the year's last weeks) in view.
            _focusedYear = widget.year;
            final focus = widget.today.year == widget.year
                ? layout.rectOf(widget.today).center.dx - constraints.maxWidth / 2
                : overflow;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (_scroll.hasClients) _scroll.jumpTo(focus.clamp(0, overflow));
            });
          }
          final map = GestureDetector(
            onTapUp: (details) {
              if (layout.dayAt(details.localPosition) case final day?) widget.onSelect(day);
            },
            child: CustomPaint(
              size: Size(layout.width, layout.height),
              painter: _YearPainter(
                layout: layout,
                byDay: widget.byDay,
                most: most,
                today: widget.today,
                picked: widget.picked,
                scheme: theme.colorScheme,
                labelStyle: theme.textTheme.labelSmall!.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          );
          return overflow > 0
              ? SingleChildScrollView(
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  child: map,
                )
              : map;
        },
      ),
    );
  }
}

class _YearPainter extends CustomPainter {
  _YearPainter({
    required this.layout,
    required this.byDay,
    required this.most,
    required this.today,
    required this.picked,
    required this.scheme,
    required this.labelStyle,
  });

  final YearHeatmapLayout layout;
  final Map<DateTime, List<Run>> byDay;
  final int most;
  final DateTime today;
  final DateTime? picked;
  final ColorScheme scheme;
  final TextStyle labelStyle;

  @override
  void paint(Canvas canvas, Size size) {
    final cell = layout.cell;
    const gap = YearHeatmapLayout.gap;
    final fill = Paint();
    final ring = Paint()..style = PaintingStyle.stroke;
    final radius = Radius.circular(math.min(3, cell / 4));
    for (var i = 0; i < 366; i++) {
      final day = DateTime(layout.year, 1, 1 + i);
      if (day.year != layout.year) break;
      final rect = layout.rectOf(day);
      if (day.day == 1) {
        _text(_short(_monthNames[day.month - 1]))
            .paint(canvas, Offset(rect.left, 7 * (cell + gap) + 2));
      }
      fill.color = activityColor(scheme, byDay[day]?.length ?? 0, most);
      final rrect = RRect.fromRectAndRadius(rect, radius);
      canvas.drawRRect(rrect, fill);
      if (day == picked || day == today) {
        ring
          ..color = day == picked ? scheme.onSurface : scheme.primary
          ..strokeWidth = day == picked ? 2 : 1.5;
        canvas.drawRRect(rrect.deflate(ring.strokeWidth / 2), ring);
      }
    }
  }

  TextPainter _text(String text) => TextPainter(
    text: TextSpan(text: text, style: labelStyle),
    textDirection: TextDirection.ltr,
  )..layout();

  @override
  bool shouldRepaint(_YearPainter old) =>
      old.layout.year != layout.year ||
      old.layout.cell != layout.cell ||
      old.byDay != byDay ||
      old.picked != picked ||
      old.today != today ||
      old.scheme != scheme;
}

/// The runs that started on the picked day, as chips that open them. A busy
/// day shows its first [_collapsedRuns] and a button to show the rest, so the
/// page below stays in reach; a day of up to [_collapseAbove] shows them all.
class _DayRuns extends StatefulWidget {
  const _DayRuns({required this.day, required this.runs, required this.onOpen});

  final DateTime? day;
  final List<Run>? runs;
  final void Function(Run run) onOpen;

  @override
  State<_DayRuns> createState() => _DayRunsState();
}

/// A day with more runs than this starts folded to [_collapsedRuns].
const _collapseAbove = 16;

/// How many runs a folded busy day shows.
const _collapsedRuns = 12;

class _DayRunsState extends State<_DayRuns> {
  /// Whether a busy day shows all its runs.
  bool _all = false;
  final _heading = GlobalKey();

  @override
  void didUpdateWidget(_DayRuns old) {
    super.didUpdateWidget(old);
    if (old.day != widget.day) _all = false;
  }

  void _fold() {
    setState(() => _all = false);
    // The list shrinks under the reader: bring the day's heading back into
    // view if it had scrolled off the top.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final heading = _heading.currentContext;
      if (heading != null && heading.mounted) {
        Scrollable.ensureVisible(
          heading,
          duration: const Duration(milliseconds: 200),
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final day = widget.day;
    if (day == null) return Text('Tap a day to see its runs.', style: muted);
    final runs = widget.runs;
    final long = runs != null && runs.length > _collapseAbove;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${_weekdayNames[day.weekday - 1]}, ${_short(_monthNames[day.month - 1])} '
          '${day.day} · ${_count(runs?.length ?? 0)}',
          key: _heading,
          style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        if (runs == null)
          Text('No runs started that day.', style: muted)
        else
          _RunChips(
            runs: long && !_all ? runs.take(_collapsedRuns).toList() : runs,
            onOpen: widget.onOpen,
          ),
        if (long) ...[
          const SizedBox(height: 4),
          TextButton.icon(
            onPressed: _all ? _fold : () => setState(() => _all = true),
            icon: Icon(_all ? Icons.expand_less : Icons.expand_more),
            label: Text(_all ? 'Show fewer' : 'Show all ${runs.length} runs'),
          ),
        ],
      ],
    );
  }
}

/// Runs as small tappable chips: a status dot and the name.
class _RunChips extends StatelessWidget {
  const _RunChips({required this.runs, required this.onOpen});

  final List<Run> runs;
  final void Function(Run run) onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final run in runs)
          Semantics(
            button: true,
            label:
                '${run.name}, ${run.project.isEmpty ? 'no project' : run.project}, '
                '${run.status.label.toLowerCase()}',
            child: ExcludeSemantics(
              child: Tooltip(
                message: run.project.isEmpty ? run.name : '${run.project} · ${run.name}',
                child: InkWell(
                  onTap: () => onOpen(run),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 220),
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                    decoration: BoxDecoration(
                      border: Border.all(color: scheme.outlineVariant),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: run.status.color(scheme),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            run.name,
                            style: theme.textTheme.labelMedium,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

String _count(int n) => n == 0 ? 'no runs' : '$n ${n == 1 ? 'run' : 'runs'}';
