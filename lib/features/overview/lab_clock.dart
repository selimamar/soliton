import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../models/run.dart';

/// "midnight", "6 am", "noon", "6 pm".
String hourLabel(int hour) => switch (hour % 24) {
  0 => 'midnight',
  12 => 'noon',
  final h when h < 12 => '$h am',
  final h => '${h - 12} pm',
};

/// The shade behind crash-prone hours: stronger on a dark background,
/// where a faint red disappears.
Color riskyShade(ColorScheme scheme) =>
    scheme.error.withValues(alpha: scheme.brightness == Brightness.dark ? 0.2 : 0.1);

/// When runs start, by local hour of the day, and how many of those crash:
/// what the lab clock draws.
class LabClock {
  LabClock._(this.started, this.ended, this.crashed);

  /// [runs] (queued jobs are left out) by the hour they started.
  factory LabClock.of(Iterable<Run> runs) {
    final started = List.filled(24, 0), ended = List.filled(24, 0), crashed = List.filled(24, 0);
    for (final r in runs) {
      if (r.status == RunStatus.queued) continue;
      final hour = r.startedAt.toLocal().hour;
      started[hour]++;
      if (r.status == RunStatus.finished || r.status == RunStatus.crashed) ended[hour]++;
      if (r.status == RunStatus.crashed) crashed[hour]++;
    }
    return LabClock._(
      List.unmodifiable(started),
      List.unmodifiable(ended),
      List.unmodifiable(crashed),
    );
  }

  /// Runs started in each hour, 0 (midnight to 1 am) to 23.
  final List<int> started;

  /// Of those, the ones that ended (finished or crashed): live runs can't
  /// be judged yet.
  final List<int> ended;
  final List<int> crashed;

  int get totalStarted => started.fold(0, (a, b) => a + b);
  int get totalEnded => ended.fold(0, (a, b) => a + b);
  int get totalCrashed => crashed.fold(0, (a, b) => a + b);

  /// The share of ended runs that crashed; null with none ended.
  double? get crashRate => totalEnded == 0 ? null : totalCrashed / totalEnded;

  /// The hour most runs start in; null with none.
  int? get busiest {
    if (totalStarted == 0) return null;
    var best = 0;
    for (var h = 1; h < 24; h++) {
      if (started[h] > started[best]) best = h;
    }
    return best;
  }

  /// The stretch of 2 to 6 hours (starting and ending on hours with ended
  /// runs) whose runs crash most often compared with the rest, when it
  /// stands out: at least 3 ended runs on each side, 2
  /// crashes in it, and twice the rest's crash rate (or the rest never
  /// crashed). Null otherwise.
  RiskyHours? get riskiest {
    RiskyHours? best;
    for (var hours = 2; hours <= 6; hours++) {
      for (var from = 0; from < 24; from++) {
        // It starts and ends on hours that had runs end.
        if (ended[from] == 0 || ended[(from + hours - 1) % 24] == 0) continue;
        var e = 0, c = 0;
        for (var k = 0; k < hours; k++) {
          e += ended[(from + k) % 24];
          c += crashed[(from + k) % 24];
        }
        final restEnded = totalEnded - e, restCrashed = totalCrashed - c;
        if (e < 3 || c < 2 || restEnded < 3) continue;
        final rate = c / e, restRate = restCrashed / restEnded;
        final ratio = restRate == 0 ? double.infinity : rate / restRate;
        if (ratio < 2) continue;
        final candidate = RiskyHours(from: from, hours: hours, ended: e, crashed: c, ratio: ratio);
        // The strongest; between equals, the higher crash rate, then the
        // shorter stretch.
        if (best == null ||
            ratio > best.ratio ||
            (ratio == best.ratio &&
                (rate > best.rate || (rate == best.rate && hours < best.hours)))) {
          best = candidate;
        }
      }
    }
    return best;
  }
}

/// Hours of the day whose runs crash unusually often (see [LabClock.riskiest]).
class RiskyHours {
  const RiskyHours({
    required this.from,
    required this.hours,
    required this.ended,
    required this.crashed,
    required this.ratio,
  });

  /// The first hour, 0 to 23.
  final int from;
  final int hours;
  final int ended;
  final int crashed;

  /// How many times the rest's crash rate; infinite if the rest never crashed.
  final double ratio;

  /// The share of its ended runs that crashed.
  double get rate => crashed / ended;

  bool contains(int hour) => (hour - from) % 24 < hours;

  /// "Runs started between midnight and 4 am crash 3× as often (8 of 9)."
  String get sentence {
    final when = 'between ${hourLabel(from)} and ${hourLabel(from + hours)}';
    if (ratio.isInfinite) {
      return 'Of the runs started $when, $crashed of $ended crashed; none of the others did.';
    }
    final times = ratio >= 3 ? '${ratio.round()}' : ratio.toStringAsFixed(1);
    return 'Runs started $when crash $times× as often ($crashed of $ended).';
  }
}

/// The lab clock: a 24-hour dial with a bar per hour, as long as the number
/// of runs started in it, the part that crashed in red, and the share of
/// ended runs that crashed in the middle. Tap an hour for its numbers.
class LabClockView extends StatefulWidget {
  const LabClockView({super.key, required this.clock});

  final LabClock clock;

  @override
  State<LabClockView> createState() => _LabClockViewState();
}

class _LabClockViewState extends State<LabClockView> {
  int? _hour;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final clock = widget.clock;
    final risky = clock.riskiest;
    final rate = clock.crashRate;
    final busiest = clock.busiest;
    final hour = _hour;

    final summary = [
      if (busiest != null)
        'Most runs start between ${hourLabel(busiest)} and ${hourLabel(busiest + 1)} '
            '(${clock.started[busiest]}).',
      if (rate != null) '${(rate * 100).round()}% of the runs that ended crashed.',
      ?risky?.sentence,
    ].join(' ');

    final String detail;
    if (hour != null) {
      final started = clock.started[hour];
      detail =
          '${hourLabel(hour)} to ${hourLabel(hour + 1)}: '
          '${started == 0 ? 'no runs started' : '$started started'}'
          '${clock.ended[hour] > 0 ? ', ${clock.crashed[hour]} of ${clock.ended[hour]} ended crashed' : ''}.';
    } else {
      detail = summary.isEmpty ? 'No runs started in this period.' : summary;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('When you start runs (bar length) and how many crash (red), by hour.', style: muted),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, constraints) {
            final size = math.min(constraints.maxWidth, 300.0);
            final layout = LabClockLayout(size);
            return Center(
              child: Semantics(
                container: true,
                label: summary.isEmpty ? 'No runs started.' : summary,
                child: GestureDetector(
                  onTapUp: (details) {
                    final h = layout.hourAt(details.localPosition);
                    setState(() => _hour = h == null || h == _hour ? null : h);
                  },
                  child: CustomPaint(
                    size: Size.square(size),
                    painter: _LabClockPainter(
                      clock: clock,
                      layout: layout,
                      risky: risky,
                      picked: hour,
                      scheme: scheme,
                      labelStyle: theme.textTheme.labelSmall!.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                      rateStyle: theme.textTheme.titleLarge!.copyWith(
                        fontWeight: FontWeight.w600,
                        fontFeatures: AppText.tabular,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        _Legend(risky: risky != null),
        const SizedBox(height: 6),
        ExcludeSemantics(child: Text(detail, style: theme.textTheme.bodySmall)),
      ],
    );
  }
}

/// Where the lab clock's parts go in a [size] × [size] square.
class LabClockLayout {
  LabClockLayout(this.size)
    : center = Offset(size / 2, size / 2),
      outer = size / 2 - labelRoom,
      inner = (size / 2 - labelRoom) * 0.42;

  /// Around the dial, for the hour labels.
  static const labelRoom = 24.0;

  final double size;
  final Offset center;

  /// The longest bar's end.
  final double outer;

  /// Where bars start; the crash rate sits inside.
  final double inner;

  double get barLength => outer - inner;

  /// The hour under [point], or null (the middle, the corners).
  int? hourAt(Offset point) {
    final d = point - center;
    if (d.distance < inner * 0.6 || d.distance > outer + labelRoom) return null;
    // Clockwise from the top.
    var angle = math.atan2(d.dx, -d.dy);
    if (angle < 0) angle += 2 * math.pi;
    return (angle / (2 * math.pi) * 24).floor() % 24;
  }

  /// The wedge for [hour] from radius [from] to [to].
  Path wedge(int hour, double from, double to, {double gap = 0.035}) {
    const step = 2 * math.pi / 24;
    final start = hour * step + gap - math.pi / 2;
    final sweep = step - 2 * gap;
    return Path()
      ..arcTo(Rect.fromCircle(center: center, radius: to), start, sweep, true)
      ..arcTo(Rect.fromCircle(center: center, radius: from), start + sweep, -sweep, false)
      ..close();
  }
}

class _LabClockPainter extends CustomPainter {
  _LabClockPainter({
    required this.clock,
    required this.layout,
    required this.risky,
    required this.picked,
    required this.scheme,
    required this.labelStyle,
    required this.rateStyle,
  });

  final LabClock clock;
  final LabClockLayout layout;
  final RiskyHours? risky;
  final int? picked;
  final ColorScheme scheme;
  final TextStyle labelStyle;
  final TextStyle rateStyle;

  @override
  void paint(Canvas canvas, Size size) {
    final c = layout.center;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = scheme.outlineVariant;
    canvas.drawCircle(c, layout.outer, ring);
    canvas.drawCircle(c, layout.inner + layout.barLength / 2, ring);
    canvas.drawCircle(c, layout.inner, ring);

    final most = clock.started.fold(0, math.max);
    final fill = Paint();
    for (var h = 0; h < 24; h++) {
      if (risky?.contains(h) ?? false) {
        fill.color = riskyShade(scheme);
        canvas.drawPath(layout.wedge(h, layout.inner, layout.outer, gap: 0), fill);
      }
      if (h == picked) {
        fill.color = scheme.onSurface.withValues(alpha: 0.08);
        canvas.drawPath(layout.wedge(h, layout.inner, layout.outer + 4, gap: 0), fill);
      }
      final started = clock.started[h];
      if (started == 0 || most == 0) continue;
      double radius(int n) => layout.inner + math.max(2, layout.barLength * n / most);
      fill.color = scheme.outline.withValues(alpha: h == picked ? 0.9 : 0.55);
      canvas.drawPath(layout.wedge(h, layout.inner, radius(started)), fill);
      if (clock.crashed[h] > 0) {
        fill.color = scheme.error;
        canvas.drawPath(layout.wedge(h, layout.inner, radius(clock.crashed[h])), fill);
      }
    }

    for (final h in const [0, 6, 12, 18]) {
      final text = _text(hourLabel(h), labelStyle);
      final angle = h / 24 * 2 * math.pi;
      final r = layout.outer + LabClockLayout.labelRoom / 2;
      final at = c + Offset(math.sin(angle) * r, -math.cos(angle) * r);
      // Centred on its point, kept inside the square.
      final dx = (at.dx - text.width / 2).clamp(0.0, size.width - text.width);
      text.paint(canvas, Offset(dx, at.dy - text.height / 2));
    }

    final rate = clock.crashRate;
    final value = _text(rate == null ? '—' : '${(rate * 100).round()}%', rateStyle);
    final caption = _text('crashed', labelStyle);
    final top = c.dy - (value.height + caption.height) / 2;
    value.paint(canvas, Offset(c.dx - value.width / 2, top));
    caption.paint(canvas, Offset(c.dx - caption.width / 2, top + value.height));
  }

  static TextPainter _text(String text, TextStyle style) => TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
  )..layout();

  @override
  bool shouldRepaint(_LabClockPainter old) =>
      old.clock != clock ||
      old.layout.size != layout.size ||
      old.picked != picked ||
      old.scheme != scheme;
}

class _Legend extends StatelessWidget {
  const _Legend({required this.risky});

  /// Whether crash-prone hours are shaded.
  final bool risky;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final style = theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
    Widget item(Color color, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(2)),
        ),
        const SizedBox(width: 4),
        Text(label, style: style),
      ],
    );
    return ExcludeSemantics(
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 14,
        runSpacing: 4,
        children: [
          item(scheme.outline.withValues(alpha: 0.55), 'Started'),
          item(scheme.error, 'Crashed'),
          if (risky) item(riskyShade(scheme), 'Crash-prone hours'),
        ],
      ),
    );
  }
}
