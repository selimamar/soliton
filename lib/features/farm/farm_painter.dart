import 'dart:math' as math;
import 'dart:typed_data' show Float32List;
import 'dart:ui' show PointMode;

import 'package:flutter/semantics.dart' show SemanticsProperties;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../models/run.dart';
import '../../shared/formatters.dart';
import 'farm_beasts.dart';
import 'farm_palette.dart';
import 'farm_settings.dart';
import 'farm_sky.dart';
import 'farm_world.dart';

// The farm is drawn in two layers: the scene (grass, coop, nest, pond,
// trees), painted once per size and style, and the creatures (ducks, eggs,
// shell shards, labels), repainted every frame. Shapes are drawn in a duck's
// own coordinates, feet at the origin and facing right, about 50 units tall.

/// How a duck or an egg is labelled in the figure: (a), (b)… in Ink, 01,
/// 02… in Lab, nothing in Paper.
String? farmLabel(AppStyle style, int index) => switch (style) {
  AppStyle.paper => null,
  AppStyle.ink => index < 26 ? '(${String.fromCharCode(0x61 + index)})' : '(${index + 1})',
  AppStyle.lab => (index + 1).toString().padLeft(2, '0'),
};

/// What a screen reader says for [run] on the farm, a finished one being
/// [animal].
String farmSemanticsLabel(Run run, {FarmAnimal animal = FarmAnimal.duck}) {
  final kind = switch (run.status) {
    RunStatus.queued => 'egg not yet laid, queued',
    RunStatus.finished => animal.label.toLowerCase(),
    RunStatus.live => 'egg, ${(run.progress * 100).round()}% trained',
    RunStatus.crashed => 'cracked egg, crashed',
  };
  final params = run.parameterCount > 0 ? ', ${formatCount(run.parameterCount)} parameters' : '';
  return '${run.name}, $kind$params';
}

/// Paints the farm's ground, buildings and pond: everything that doesn't
/// move. Wrap it in a [RepaintBoundary]: it only repaints when the size or
/// style changes.
class FarmScenePainter extends CustomPainter {
  FarmScenePainter({
    required this.layout,
    required this.palette,
    required this.labelStyle,
    this.season = FarmSeason.summer,
  });

  final FarmLayout layout;

  /// Already in the [season]'s colours ([FarmPalette.seasoned]).
  final FarmPalette palette;

  /// Brings spring flowers, autumn leaves on the grass, or winter's snow
  /// and ice.
  final FarmSeason season;

  /// For Lab's zone labels (COOP, INCUBATOR).
  final TextStyle labelStyle;

  @override
  void paint(Canvas canvas, Size size) {
    final p = palette;
    final l = layout;
    final fill = Paint();
    canvas.drawRect(Offset.zero & size, fill..color = p.ground);
    switch (p.style) {
      case AppStyle.paper:
        _paperScene(canvas, size, p, l);
      case AppStyle.ink:
        _inkScene(canvas, size, p, l);
      case AppStyle.lab:
        _labScene(canvas, size, p, l);
    }
  }

  /// The dirt path from the nest down to the bottom edge, as a centre line.
  static Path _pathLine(FarmLayout l, Size size) => Path()
    ..moveTo(l.nest.center.dx, l.nest.bottom - 4)
    ..cubicTo(
      l.nest.center.dx - 40,
      l.nest.bottom + size.height * 0.3,
      size.width * 0.55,
      size.height * 0.6,
      size.width * 0.45,
      size.height + 10,
    );

  static Iterable<Offset> _scatter(FarmLayout l, int seed, double perArea) sync* {
    final random = math.Random(seed);
    final p = l.pasture;
    final count = (p.width * p.height * perArea).round().clamp(8, 160);
    for (var i = 0; i < count; i++) {
      yield Offset(p.left + random.nextDouble() * p.width, p.top + random.nextDouble() * p.height);
    }
  }

  void _paperScene(Canvas canvas, Size size, FarmPalette p, FarmLayout l) {
    final fill = Paint();
    for (final dot in _scatter(l, 3, 1 / 2600)) {
      canvas.drawCircle(dot, 1.8, fill..color = p.groundMark);
    }
    _groundCover(canvas, l, outline: null);
    canvas.drawPath(
      _pathLine(l, size),
      Paint()
        ..color = p.path
        ..style = PaintingStyle.stroke
        ..strokeWidth = 40,
    );
    // The coop's roof from above, its shady half darker, and its door.
    final coop = RRect.fromRectAndRadius(l.coop, const Radius.circular(4));
    canvas.drawRRect(coop, fill..color = p.roof);
    canvas
      ..save()
      ..clipRRect(coop)
      ..drawRect(
        Rect.fromLTRB(l.coop.left, l.coop.top, l.coop.center.dx, l.coop.bottom),
        fill..color = p.roofShade,
      )
      ..restore();
    if (season == FarmSeason.winter) {
      // Snow on both slopes of the roof, the eaves showing round it; the
      // shady slope a little greyer.
      final snow = l.coop.deflate(4);
      final (lit, shady) = p.dark
          ? (const Color(0xFFB9C2CB), const Color(0xFF9AA4AE))
          : (const Color(0xFFFAFCFD), const Color(0xFFDDE5EB));
      canvas
        ..drawRRect(
          RRect.fromLTRBAndCorners(
            snow.left,
            snow.top,
            l.coop.center.dx - 1,
            snow.bottom,
            topLeft: const Radius.circular(6),
            bottomLeft: const Radius.circular(6),
          ),
          fill..color = shady,
        )
        ..drawRRect(
          RRect.fromLTRBAndCorners(
            l.coop.center.dx + 1,
            snow.top,
            snow.right,
            snow.bottom,
            topRight: const Radius.circular(6),
            bottomRight: const Radius.circular(6),
          ),
          fill..color = lit,
        );
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(l.coop.center.dx, l.coop.bottom), width: 36, height: 8),
        const Radius.circular(2),
      ),
      fill..color = p.dark ? const Color(0xFF5A3A2A) : const Color(0xFF7A4A35),
    );
    _nest(canvas, p, l, fill, outline: null);
    final pond = _blob(l.pond);
    canvas.drawPath(pond, fill..color = p.water);
    canvas.drawPath(
      _blob(l.pond.deflate(l.pond.shortestSide * 0.08).shift(const Offset(4, 3))),
      fill..color = p.waterLight,
    );
    if (season == FarmSeason.winter) {
      _ice(canvas, l, p.dark ? const Color(0xFF7E95A6) : const Color(0xFFFFFFFF), 1.6);
    } else {
      _waterMarks(canvas, l, p.waterMark, 1.5);
    }
    for (final (centre, r) in l.trees) {
      canvas
        ..drawCircle(centre, r, fill..color = p.tree)
        ..drawCircle(centre.translate(-r * 0.22, -r * 0.27), r * 0.66, fill..color = p.treeLight);
      if (season == FarmSeason.winter) {
        // Snow caught in the bare branches.
        final snow = Paint()..color = p.dark ? const Color(0xFFB9C2CB) : const Color(0xFFFAFCFD);
        for (final (x, y, k) in const [
          (-0.35, -0.4, 0.22),
          (0.2, -0.2, 0.16),
          (-0.05, 0.3, 0.14),
          (0.42, 0.25, 0.12),
        ]) {
          canvas.drawCircle(centre.translate(x * r, y * r), k * r, snow);
        }
      }
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius((Offset.zero & size).deflate(6), const Radius.circular(4)),
      Paint()
        ..color = p.border
        ..style = PaintingStyle.stroke,
    );
  }

  void _inkScene(Canvas canvas, Size size, FarmPalette p, FarmLayout l) {
    final fill = Paint();
    final line = Paint()
      ..color = p.line!
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(
      _pathLine(l, size),
      Paint()
        ..color = p.path
        ..style = PaintingStyle.stroke
        ..strokeWidth = 40,
    );
    // Sparse stipple for the grass, in small clusters.
    for (final dot in _scatter(l, 4, 1 / 8000)) {
      for (final o in const [Offset.zero, Offset(3, 1.5), Offset(1.2, 3.2)]) {
        canvas.drawCircle(dot + o, 0.9, fill..color = p.groundMark);
      }
    }
    _groundCover(canvas, l, outline: line);
    // The coop, its shady half lightly hatched.
    final coop = l.coop;
    canvas.drawRect(coop, fill..color = p.roof);
    final shade = Rect.fromLTRB(coop.left, coop.top, coop.center.dx, coop.bottom);
    canvas
      ..drawRect(shade, fill..color = p.roofShade)
      ..save()
      ..clipRect(shade);
    final hatch = Paint()
      ..color = p.groundMark
      ..strokeWidth = 0.7;
    for (var x = shade.left - shade.height; x < shade.right; x += 6) {
      canvas.drawLine(Offset(x, shade.bottom), Offset(x + shade.height, shade.top), hatch);
    }
    canvas
      ..restore()
      ..drawRect(coop, line)
      ..drawLine(Offset(coop.center.dx, coop.top), Offset(coop.center.dx, coop.bottom), line);
    final door = Rect.fromLTWH(coop.center.dx - 16, coop.bottom, 32, 6);
    canvas
      ..drawRect(door, fill..color = p.roof)
      ..drawRect(door, line..strokeWidth = 0.8);
    _nest(canvas, p, l, fill, outline: line..strokeWidth = 0.9);
    final pond = _blob(l.pond);
    canvas
      ..drawPath(pond, fill..color = p.water)
      ..drawPath(pond, line..strokeWidth = 1);
    if (season == FarmSeason.winter) {
      _ice(canvas, l, p.waterMark, 0.9);
    } else {
      _waterMarks(canvas, l, p.waterMark, 0.9);
    }
    for (final (centre, r) in l.trees) {
      canvas
        ..drawCircle(centre, r, fill..color = p.tree)
        ..drawCircle(centre, r, line..strokeWidth = 1);
      final leaf = Paint()
        ..color = p.treeLight
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8;
      for (final o in [Offset(-r * 0.4, -r * 0.15), Offset(r * 0.05, r * 0.3)]) {
        final a = centre + o;
        canvas.drawPath(
          Path()
            ..moveTo(a.dx, a.dy)
            ..quadraticBezierTo(a.dx + r * 0.15, a.dy - r * 0.2, a.dx + r * 0.3, a.dy),
          leaf,
        );
      }
    }
    canvas.drawRect((Offset.zero & size).deflate(8), line..strokeWidth = 0.8);
  }

  void _labScene(Canvas canvas, Size size, FarmPalette p, FarmLayout l) {
    final fill = Paint();
    final dots = <Offset>[
      for (var y = 8.0; y < size.height; y += 16)
        for (var x = 8.0; x < size.width; x += 16) Offset(x, y),
    ];
    canvas.drawPoints(
      PointMode.points,
      dots,
      Paint()
        ..color = p.groundMark
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round,
    );
    final outline = Paint()
      ..color = p.border
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    drawDashed(
      canvas,
      _pathLine(l, size),
      Paint()
        ..color = p.path
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..strokeCap = StrokeCap.round,
      dash: 0.1,
      gap: 5,
    );
    final coop = RRect.fromRectAndRadius(l.coop, const Radius.circular(2));
    canvas
      ..drawRRect(coop, fill..color = p.roof)
      ..drawRRect(coop, outline);
    _label(canvas, 'COOP', l.coop.topLeft.translate(8, 6), p.muted);
    final incubator = l.nest.inflate(6);
    canvas.drawRRect(
      RRect.fromRectAndRadius(incubator, const Radius.circular(2)),
      fill..color = p.nest,
    );
    drawDashed(
      canvas,
      Path()..addRRect(RRect.fromRectAndRadius(incubator, const Radius.circular(2))),
      Paint()
        ..color = p.accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
      dash: 4,
      gap: 3,
    );
    _label(canvas, 'INCUBATOR', incubator.bottomLeft.translate(0, 4), p.accent);
    // The pond as contour lines, like a depth chart.
    canvas.drawPath(_blob(l.pond), fill..color = p.water);
    for (final (i, k) in const [1.0, 0.78, 0.56, 0.34].indexed) {
      final r = Rect.fromCenter(
        center: l.pond.center,
        width: l.pond.width * k,
        height: l.pond.height * k,
      );
      canvas.drawPath(
        _blob(r),
        Paint()
          ..color = p.accent.withValues(alpha: 1 - i * 0.2)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.8,
      );
    }
    if (season == FarmSeason.winter) {
      _ice(canvas, l, p.accent, 0.9);
      _label(canvas, 'ICE', l.pond.bottomCenter.translate(-8, 4), p.accent);
    }
    for (final (centre, r) in l.trees) {
      canvas.drawCircle(centre, r * 0.75, outline);
      canvas
        ..drawLine(centre.translate(-4, 0), centre.translate(4, 0), outline..color = p.muted)
        ..drawLine(centre.translate(0, -4), centre.translate(0, 4), outline);
      outline.color = p.border;
    }
    for (var y = 40.0; y < size.height; y += 40) {
      canvas
        ..drawLine(Offset(0, y), Offset(6, y), outline)
        ..drawLine(Offset(size.width - 6, y), Offset(size.width, y), outline);
    }
    for (var x = 40.0; x < size.width; x += 40) {
      canvas.drawLine(Offset(x, size.height - 6), Offset(x, size.height), outline);
    }
  }

  void _label(Canvas canvas, String text, Offset at, Color color) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: labelStyle.copyWith(color: color),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(canvas, at);
    painter.dispose();
  }

  void _nest(Canvas canvas, FarmPalette p, FarmLayout l, Paint fill, {required Paint? outline}) {
    canvas.drawOval(l.nest, fill..color = p.nest);
    if (outline != null) canvas.drawOval(l.nest, outline);
    canvas.drawOval(
      Rect.fromCenter(
        center: l.nest.center.translate(0, 2),
        width: l.nest.width * 0.78,
        height: l.nest.height * 0.62,
      ),
      fill..color = p.nestInner,
    );
    final straw = Paint()
      ..color = p.straw
      ..strokeWidth = outline == null ? 2 : 0.8
      ..strokeCap = StrokeCap.round;
    final n = l.nest;
    for (final (a, b) in [
      (Offset(n.left + 8, n.center.dy - 10), const Offset(10, 4)),
      (Offset(n.right - 22, n.center.dy - 12), const Offset(12, 5)),
      (Offset(n.left + 14, n.center.dy + 16), const Offset(12, -3)),
      (Offset(n.right - 28, n.center.dy + 16), const Offset(14, -2)),
    ]) {
      canvas.drawLine(a, a + b, straw);
    }
  }

  /// Spring's flowers or autumn's fallen leaves on the grass.
  void _groundCover(Canvas canvas, FarmLayout l, {required Paint? outline}) {
    if (season != FarmSeason.spring && season != FarmSeason.autumn) return;
    final p = palette;
    final fill = Paint();
    final random = math.Random(11);
    for (final at in _scatter(l, 9, 1 / 9000)) {
      if (season == FarmSeason.spring) {
        for (var i = 0; i < 5; i++) {
          final a = i / 5 * 2 * math.pi;
          canvas.drawCircle(
            at + Offset(math.cos(a), math.sin(a)) * 2.4,
            1.7,
            fill..color = p.dark ? const Color(0xFFC9C3D0) : const Color(0xFFFFFFFF),
          );
        }
        canvas.drawCircle(at, 1.3, fill..color = const Color(0xFFE8C04A));
        if (outline != null) canvas.drawCircle(at, 4.2, outline..strokeWidth = 0.5);
      } else {
        final leaf = Rect.fromCenter(center: at, width: 7, height: 3.6);
        canvas
          ..save()
          ..translate(at.dx, at.dy)
          ..rotate(random.nextDouble() * math.pi)
          ..translate(-at.dx, -at.dy)
          ..drawOval(
            leaf,
            fill
              ..color = [
                const Color(0xFFD9824A),
                const Color(0xFFC25B3F),
                const Color(0xFFE2B254),
              ][random.nextInt(3)].withValues(alpha: p.dark ? 0.7 : 1),
          );
        if (outline != null) canvas.drawOval(leaf, outline..strokeWidth = 0.6);
        canvas.restore();
      }
    }
  }

  /// Cracks across a frozen pond.
  void _ice(Canvas canvas, FarmLayout l, Color color, double width) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeJoin = StrokeJoin.round;
    final c = l.pond.center, rx = l.pond.width / 2, ry = l.pond.height / 2;
    for (final crack in const [
      [(-0.7, -0.2), (-0.35, 0.05), (-0.1, -0.3), (0.25, -0.15)],
      [(0.05, 0.25), (0.3, 0.4), (0.55, 0.1)],
      [(-0.35, 0.05), (-0.45, 0.45)],
    ]) {
      final path = Path();
      for (final (i, (x, y)) in crack.indexed) {
        final at = c + Offset(x * rx, y * ry);
        i == 0 ? path.moveTo(at.dx, at.dy) : path.lineTo(at.dx, at.dy);
      }
      canvas.drawPath(path, paint);
    }
  }

  void _waterMarks(Canvas canvas, FarmLayout l, Color color, double width) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    final c = l.pond.center, rx = l.pond.width / 2, ry = l.pond.height / 2;
    for (final (x, y, w) in const [
      (-0.65, -0.45, 0.32),
      (-0.05, -0.75, 0.26),
      (0.4, 0.1, 0.3),
      (-0.45, 0.6, 0.24),
    ]) {
      final a = c + Offset(x * rx, y * ry);
      canvas.drawLine(a, a.translate(w * rx, 0), paint);
    }
  }

  @override
  bool shouldRepaint(FarmScenePainter old) =>
      // The world makes a new layout only when something moved: the size,
      // the bottom inset, or the nest growing for more eggs (which the
      // size alone misses, leaving the old nest drawn).
      !identical(old.layout, layout) ||
      old.season != season ||
      old.palette.ground != palette.ground ||
      old.palette.style != palette.style ||
      old.palette.dark != palette.dark ||
      old.palette.accent != palette.accent;
}

/// A smooth, slightly irregular closed curve around the ellipse in [r]:
/// the pond's edge.
Path _blob(Rect r) {
  const n = 10;
  final points = [
    for (var i = 0; i < n; i++)
      () {
        final a = i / n * 2 * math.pi;
        final k = 1 + 0.07 * math.sin(3 * a + 0.5) + 0.04 * math.cos(5 * a);
        return r.center + Offset(math.cos(a) * r.width / 2 * k, math.sin(a) * r.height / 2 * k);
      }(),
  ];
  // Catmull-Rom through the points, as cubic Béziers.
  final path = Path()..moveTo(points[0].dx, points[0].dy);
  for (var i = 0; i < n; i++) {
    final p0 = points[(i - 1 + n) % n], p1 = points[i];
    final p2 = points[(i + 1) % n], p3 = points[(i + 2) % n];
    final c1 = p1 + (p2 - p0) / 6, c2 = p2 - (p3 - p1) / 6;
    path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, p2.dx, p2.dy);
  }
  return path..close();
}

/// Strokes [path] as dashes of [dash] with [gap] between (a short [dash]
/// and round caps make dots), in a single draw. With a [key] naming the
/// shape, the dashes are cut once and reused.
void drawDashed(
  Canvas canvas,
  Path path,
  Paint paint, {
  required double dash,
  required double gap,
  Object? key,
}) {
  if (key != null) {
    canvas.drawPath(_dashedPath(key, () => path, dash, gap), paint);
    return;
  }
  final out = Path();
  for (final metric in path.computeMetrics()) {
    for (var d = 0.0; d < metric.length; d += dash + gap) {
      out.addPath(metric.extractPath(d, math.min(d + dash, metric.length)), Offset.zero);
    }
  }
  canvas.drawPath(out, paint);
}

/// Parses the few SVG path commands the shapes below use (M, L, H, C, Q
/// and Z, absolute, plus relative l).
Path svgPath(String d) {
  final tokens = RegExp(r'[MLHCQZl]|-?\d*\.?\d+').allMatches(d).map((m) => m[0]!).toList();
  final path = Path();
  var i = 0, command = 'M';
  var x = 0.0, y = 0.0;
  double next() => double.parse(tokens[i++]);
  while (i < tokens.length) {
    if (RegExp(r'^[A-Za-z]$').hasMatch(tokens[i])) command = tokens[i++];
    switch (command) {
      case 'M':
        path.moveTo(x = next(), y = next());
        command = 'L';
      case 'L':
        path.lineTo(x = next(), y = next());
      case 'l':
        path.lineTo(x += next(), y += next());
      case 'H':
        path.lineTo(x = next(), y);
      case 'C':
        final c = [next(), next(), next(), next()];
        path.cubicTo(c[0], c[1], c[2], c[3], x = next(), y = next());
      case 'Q':
        final c = [next(), next()];
        path.quadraticBezierTo(c[0], c[1], x = next(), y = next());
      case 'Z':
        path.close();
    }
  }
  return path;
}

abstract final class _Shapes {
  static final body = svgPath(
    'M-22 -33 C-19 -34 -15 -31 -12 -29 C-3 -31 9 -31 14 -24 C18 -18 14 -11 3 -11 H-8 '
    'C-17 -11 -20 -17 -19 -24 C-19 -27 -21 -30 -22 -33Z',
  );
  static final belly = svgPath(
    'M-18.6 -20.5 C-16.6 -14 -12 -11.5 -6 -11.5 H3 C9.5 -11.5 14.5 -14 14.6 -19 '
    'C10 -15 -6 -14 -18.6 -20.5Z',
  );
  static final wing = svgPath('M-12 -24 C-8 -29 3 -29 7 -23 C2 -19 -7 -19 -12 -24Z');
  static final neck = svgPath('M4 -27 C3 -32 3 -36 4 -39 L15 -39 C15 -35 14 -31 13 -25Z');
  static final neckSides = svgPath(
    'M4 -27.5 C3 -31 3 -34 3.4 -36.5 M13 -25.5 C14 -30 14.8 -34 15.2 -36',
  );
  static final shine = svgPath('M3 -46 C5 -50 11 -51 14 -49');
  static final bill = svgPath(
    'M16 -43 C22 -43.5 26.5 -41.5 26.5 -39.5 C26.5 -37.5 22 -36.5 16.5 -37Z',
  );
  static final mouth = svgPath('M17 -39.6 C20 -39.4 23 -39.4 26 -39.6');
  static final foot = svgPath('M-2 0 L7 0 Q8 -2.5 5 -3 L0 -3Z');
  static final shell = svgPath(
    'M0 -26 C7.5 -26 10.5 -14 10.5 -8 C10.5 -1 6 2 0 2 C-6 2 -10.5 -1 -10.5 -8 '
    'C-10.5 -14 -7.5 -26 0 -26Z',
  );
  static final shellShade = svgPath(
    'M10.5 -8 C10.5 -1 6 2 0 2 C-4 2 -7.5 0.5 -9.3 -2.5 C-4 -1 6 -2 10.4 -9.5Z',
  );
  static final crack = svgPath('M-10 -12 l4 3 l3 -4 l3 4 l4 -3 l5 2');
  static final hairlines = svgPath('M-7 -16 l3 3 l-1 3 l4 2 M7 -18 l-2 4 l2 3');
  static final shellTop = svgPath(
    'M0 -26 C7.5 -26 10.5 -14 10.5 -11 L6 -14 L2 -10 L-2 -14 L-6 -10 L-10.5 -12 '
    'C-10.5 -14 -7.5 -26 0 -26Z',
  );
  static final shellBottom = svgPath(
    'M-10.5 -12 L-6 -10 L-2 -14 L2 -10 L6 -14 L10.5 -11 C10.5 -1 6 2 0 2 '
    'C-6 2 -10.5 -1 -10.5 -12Z',
  );
}

/// Text painters for the labels, laid out once per string.
///
/// A [halo] (Ink's outline in the page colour) is part of the key as a
/// colour, not as a `Paint` in the style: `Paint` has no value equality, so
/// a fresh one each frame would never find its painter and the cache would
/// grow by every label, every frame.
class FarmTextCache {
  final _painters = <(String, TextStyle, Color?), TextPainter>{};

  /// More than most farms show at once; past it, the cache starts afresh
  /// rather than grow without end (e.g. many percentages over a long day).
  static const _limit = 600;

  /// Call before a frame's first label. Never within a frame, which may
  /// still paint what it has got.
  void startFrame() {
    if (_painters.length >= _limit) clear();
  }

  TextPainter get(String text, TextStyle style, {Color? halo}) {
    final key = (text, style, halo);
    final cached = _painters[key];
    if (cached != null) return cached;
    return _painters[key] = TextPainter(
      text: TextSpan(
        text: text,
        style: halo == null
            ? style
            : style.copyWith(
                foreground: Paint()
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = 3.5
                  ..strokeJoin = StrokeJoin.round
                  ..color = halo,
              ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
  }

  /// How many painters are kept (for tests).
  @visibleForTesting
  int get length => _painters.length;

  void clear() {
    for (final painter in _painters.values) {
      painter.dispose();
    }
    _painters.clear();
  }
}

/// Dashed outlines, worked out once per shape: measuring a path and cutting
/// it into dashes every frame costs more than drawing it.
final _dashes = <(Object, double, double), Path>{};

/// [path] cut into dashes of [dash] with [gap] between, as one path.
/// [key] names the shape (e.g. its rectangle) so it's only cut once.
Path _dashedPath(Object key, Path Function() path, double dash, double gap) {
  final k = (key, dash, gap);
  final cached = _dashes[k];
  if (cached != null) return cached;
  if (_dashes.length > 64) _dashes.clear();
  final out = Path();
  for (final metric in path().computeMetrics()) {
    for (var d = 0.0; d < metric.length; d += dash + gap) {
      out.addPath(metric.extractPath(d, math.min(d + dash, metric.length)), Offset.zero);
    }
  }
  return _dashes[k] = out;
}

/// Paints the ducks, eggs, flying shell and labels; repaints whenever the
/// [world] moves on. Also tells screen readers where each run is.
class FarmCreaturesPainter extends CustomPainter {
  FarmCreaturesPainter({
    required this.world,
    required this.palette,
    required this.labelStyle,
    required this.text,
    required this.onSelect,
  }) : _version = world.version,
       super(repaint: world);

  final FarmWorld world;
  final FarmPalette palette;

  /// Ink's (a), (b)… and Lab's 01, 02… and egg readouts.
  final TextStyle labelStyle;
  final FarmTextCache text;
  final ValueChanged<String> onSelect;
  final int _version;

  bool get _outlined => palette.line != null;

  @override
  void paint(Canvas canvas, Size size) {
    text.startFrame();
    final p = palette;
    final open = world.openGroup != null;
    if (open) {
      _paddock(canvas, size);
    } else {
      for (final egg in world.nestedEggs) {
        _egg(canvas, egg);
      }
      for (final shard in world.shards) {
        _shard(canvas, shard);
      }
    }
    final standing = [
      for (final d in world.ducks)
        if (d.show != DuckShow.hidden) d,
    ]..sort((a, b) => a.position.dy.compareTo(b.position.dy));
    for (final duck in standing) {
      if (duck.show == DuckShow.behind) {
        // A herd's silhouettes, faded behind its leader. The layer is only
        // as big as the animal: an unbounded one is a whole-screen
        // offscreen pass per silhouette, every frame.
        canvas.saveLayer(_bounds(duck), _faded);
        _duck(canvas, duck);
        canvas.restore();
      } else {
        _duck(canvas, duck);
      }
    }
    _weather(canvas);
    _night(canvas, size);
    // Labels on top, so a duck walking by doesn't hide another's.
    if (p.style != AppStyle.paper) {
      for (final (i, duck) in world.ducks.indexed) {
        if (!duck.shown) continue;
        final selected = duck.id == world.selectedId;
        final style = labelStyle.copyWith(color: selected ? p.accent : null);
        final s = duck.scale * duck.pop;
        // Centred over the head, clear of the bill.
        _text(
          canvas,
          farmLabel(p.style, i)!,
          duck.position.translate(
            duck.facing * duck.animal.head.dx * s,
            -(duck.animal.head.dy + (duck.asleep ? 10 : 0)) * s,
          ),
          style,
          centred: true,
          above: true,
        );
      }
    }
    for (final best in [
      for (final herd in world.herds) herd.leader,
      if (open && world.openMembers.length > 1) world.openMembers.first,
    ]) {
      _rosette(canvas, best);
    }
    if (!open && world.eggsLeftOver > 0) {
      _pill(canvas, '+${world.eggsLeftOver}', world.leftOverSlot.translate(0, -18));
    }
    for (final egg in open ? const <FarmEgg>[] : world.nestedEggs) {
      if (p.style == AppStyle.lab) {
        _text(
          canvas,
          egg.crashed ? 'ERR' : '${(egg.progress * 100).round()}%',
          egg.position.translate(0, 8),
          labelStyle.copyWith(color: egg.crashed ? p.alert : p.accent),
          centred: true,
        );
      } else if (p.style == AppStyle.ink && egg.crashed) {
        _text(canvas, '†', egg.position.translate(11, -30), labelStyle.copyWith(color: p.alert));
      }
    }
    _snores(canvas);
    if (p.style == AppStyle.lab) _hud(canvas, size);
  }

  /// The season's rain, petals, leaves, snow or glints on the pond. Drawn
  /// under the night, so it darkens with everything else.
  void _weather(Canvas canvas) {
    final ink = p.style != AppStyle.paper;
    final fill = Paint();
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    // Rain is the most numerous weather: all its streaks go in one draw.
    final rain = world.flakes.where((f) => f.kind == FlakeKind.rain).toList();
    if (rain.isNotEmpty) {
      final points = Float32List(rain.length * 4);
      for (final (i, f) in rain.indexed) {
        points
          ..[i * 4] = f.position.dx
          ..[i * 4 + 1] = f.position.dy
          ..[i * 4 + 2] = f.position.dx - 1.6
          ..[i * 4 + 3] = f.position.dy + 9;
      }
      canvas.drawRawPoints(
        PointMode.lines,
        points,
        Paint()
          ..color = (ink ? p.waterMark : const Color(0xFF6E8FAE)).withValues(alpha: 0.7)
          ..strokeWidth = ink ? 0.9 : 1.3
          ..strokeCap = StrokeCap.round,
      );
    }
    for (final f in world.flakes) {
      final at = f.position;
      switch (f.kind) {
        case FlakeKind.rain:
          break; // Drawn above, all at once.
        case FlakeKind.petal:
          canvas
            ..save()
            ..translate(at.dx, at.dy)
            ..rotate(f.phase)
            ..drawOval(
              Rect.fromCenter(center: Offset.zero, width: 5, height: 3.2),
              fill..color = p.dark ? const Color(0xFFB58A98) : const Color(0xFFF0C4CF),
            )
            ..restore();
        case FlakeKind.leaf:
          final leaf = Rect.fromCenter(center: Offset.zero, width: 8, height: 4);
          canvas
            ..save()
            ..translate(at.dx, at.dy)
            ..rotate(f.phase * 1.3)
            ..drawOval(
              leaf,
              fill
                ..color = const [
                  Color(0xFFD9824A),
                  Color(0xFFC25B3F),
                  Color(0xFFE2B254),
                ][(f.speed * 100).floor() % 3],
            );
          if (_outlined) {
            canvas.drawOval(
              leaf,
              stroke
                ..color = p.line!
                ..strokeWidth = 0.6,
            );
          }
          canvas.restore();
        case FlakeKind.snow:
          final r = 1.2 + f.speed;
          canvas.drawCircle(
            at,
            r,
            fill..color = p.style == AppStyle.lab ? p.ground : const Color(0xFFFFFFFF),
          );
          if (p.style != AppStyle.paper || !p.dark) {
            canvas.drawCircle(
              at,
              r,
              stroke
                ..color = p.style == AppStyle.lab
                    ? p.accent
                    : (p.line ?? const Color(0xFF9FB4C3)).withValues(alpha: 0.6)
                ..strokeWidth = 0.5,
            );
          }
        case FlakeKind.glint:
          final k = math.max(0.0, math.sin(f.phase)) * 4;
          if (k > 0.2) {
            stroke
              ..color = (ink ? p.waterMark : const Color(0xFFFFFFFF))
              ..strokeWidth = 1.2;
            canvas
              ..drawLine(at.translate(-k, 0), at.translate(k, 0), stroke)
              ..drawLine(at.translate(0, -k), at.translate(0, k), stroke);
          }
        case FlakeKind.firefly:
          break; // Lit, so drawn over the night.
      }
    }
  }

  /// The night: a wash over the whole farm, warm at dawn and dusk; then
  /// what lights up in the dark: the lamp by the coop, the moon and stars
  /// in the pond, fireflies.
  void _night(Canvas canvas, Size size) {
    final sky = world.sky;
    final (colour, strength) = p.night;
    if (sky.warmth > 0.02 && sky.darkness > 0.02) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = const Color(0xFFF08A4B).withValues(alpha: sky.warmth * 0.16),
      );
    }
    if (sky.darkness < 0.02) return;
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = colour.withValues(alpha: sky.darkness * strength),
    );
    final lit = _smooth(0.25, 0.7, sky.darkness);
    final l = world.layout;
    // The lamp over the coop door, and its pool of light.
    final lamp = Offset(l.coop.center.dx + 26, l.coop.bottom + 2);
    canvas
      ..drawCircle(
        lamp,
        46,
        Paint()
          ..shader = RadialGradient(
            colors: [
              p.lamp.withValues(alpha: 0.32 * lit),
              p.lamp.withValues(alpha: 0),
            ],
          ).createShader(Rect.fromCircle(center: lamp, radius: 46)),
      )
      ..drawCircle(lamp, 3.2, Paint()..color = p.lamp.withValues(alpha: lit));
    // The moon in the pond (faint on ice), and a few stars.
    final ice = sky.season == FarmSeason.winter;
    final moon = l.pond.center + Offset(l.pond.width * 0.18, -l.pond.height * 0.18);
    final r = math.min(11.0, l.pond.shortestSide * 0.12);
    final glow = lit * (ice ? 0.45 : 0.9);
    final moonLayer = Rect.fromCircle(center: moon, radius: r + 2);
    canvas
      ..saveLayer(moonLayer, Paint())
      ..drawCircle(moon, r, Paint()..color = const Color(0xFFF3EFD8).withValues(alpha: glow))
      ..drawCircle(
        moon.translate(r * 0.42, -r * 0.2),
        r * 0.88,
        Paint()..blendMode = BlendMode.clear,
      )
      ..restore();
    if (!ice) {
      final star = Paint()..color = const Color(0xFFDCE6F2).withValues(alpha: lit * 0.8);
      for (final (x, y) in const [
        (-0.5, -0.1),
        (-0.2, 0.4),
        (0.35, 0.3),
        (-0.6, 0.3),
        (0.05, -0.5),
      ]) {
        canvas.drawCircle(
          l.pond.center + Offset(x * l.pond.width / 2, y * l.pond.height / 2),
          1.1,
          star,
        );
      }
    }
    final flies = _smooth(0.55, 0.95, sky.darkness);
    if (flies > 0) {
      for (final f in world.flakes) {
        if (f.kind != FlakeKind.firefly) continue;
        final on = math.max(0.0, math.sin(f.phase)) * flies;
        if (on < 0.05) continue;
        canvas
          ..drawCircle(f.position, 6, Paint()..color = p.lamp.withValues(alpha: on * 0.25))
          ..drawCircle(f.position, 1.8, Paint()..color = p.lamp.withValues(alpha: on));
      }
    }
  }

  /// An opened herd's field: the group's own paddock, fenced, over the
  /// rest of the farm.
  void _paddock(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = p.ground);
    final fence = RRect.fromRectAndRadius(
      Rect.fromLTRB(10, 52, size.width - 10, size.height - 8 - world.layout.bottomInset),
      const Radius.circular(4),
    );
    drawDashed(
      canvas,
      Path()..addRRect(fence),
      Paint()
        ..color = switch (p.style) {
          AppStyle.paper => p.dark ? const Color(0xFF7A6248) : const Color(0xFF8A6A48),
          AppStyle.ink => p.line!,
          AppStyle.lab => p.accent,
        }
        ..style = PaintingStyle.stroke
        ..strokeWidth = p.style == AppStyle.paper ? 2 : 1,
      dash: 7,
      gap: 4,
      key: fence,
    );
  }

  /// The ribbon a group's best run wears, pinned to its side.
  void _rosette(Canvas canvas, FarmDuck duck) {
    final s = duck.scale * duck.pop;
    final at = duck.centre.translate(-duck.facing * duck.animal.width * 0.18 * s, -2 * s);
    final r = 6.0 * s.clamp(0.7, 1.4);
    final gold = switch (p.style) {
      AppStyle.paper => const Color(0xFFE8B23A),
      AppStyle.ink => p.line!,
      AppStyle.lab => p.accent,
    };
    final ribbon = Paint()
      ..color = p.style == AppStyle.paper ? const Color(0xFFC9483B) : gold
      ..style = p.style == AppStyle.paper ? PaintingStyle.fill : PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final side in const [-1.0, 1.0]) {
      canvas.drawPath(
        Path()
          ..moveTo(at.dx + side * r * 0.2, at.dy)
          ..lineTo(at.dx + side * r * 0.9, at.dy + r * 1.9)
          ..lineTo(at.dx + side * r * 0.45, at.dy + r * 1.6)
          ..lineTo(at.dx + side * r * 0.1, at.dy + r * 2.0)
          ..close(),
        ribbon,
      );
    }
    final disc = Paint()
      ..color = p.style == AppStyle.paper ? gold : p.ground
      ..style = PaintingStyle.fill;
    canvas.drawCircle(at, r, disc);
    canvas.drawCircle(
      at,
      r,
      Paint()
        ..color = p.style == AppStyle.paper ? const Color(0xFFB07F1C) : gold
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    canvas.drawCircle(
      at,
      r * 0.45,
      Paint()
        ..color = p.style == AppStyle.paper ? const Color(0xFFFFE7A3) : gold
        ..style = p.style == AppStyle.paper ? PaintingStyle.fill : PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  /// A small rounded count centred under [at]: the eggs that don't fit in
  /// the nest.
  void _pill(Canvas canvas, String label, Offset at) {
    final style = labelStyle.copyWith(fontSize: 11, fontStyle: FontStyle.normal, color: p.text);
    final painter = text.get(label, style);
    final box = Rect.fromCenter(
      center: at.translate(0, painter.height / 2 + 2),
      width: painter.width + 14,
      height: painter.height + 4,
    );
    final shape = RRect.fromRectAndRadius(
      box,
      Radius.circular(p.style == AppStyle.paper ? box.height / 2 : 2),
    );
    final fill = switch (p.style) {
      AppStyle.paper => p.dark ? const Color(0xFF2E343B) : const Color(0xFFFFFFFF),
      _ => p.ground,
    };
    canvas.drawRRect(shape, Paint()..color = fill.withValues(alpha: 0.94));
    canvas.drawRRect(
      shape,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = p.style == AppStyle.ink ? p.line! : p.border,
    );
    painter.paint(canvas, box.topLeft.translate(7, 2));
  }

  /// "z" over each sleeping animal, drifting up.
  void _snores(Canvas canvas) {
    final style = labelStyle.copyWith(
      color: p.style == AppStyle.lab ? p.accent : const Color(0xFFDCE6F2),
      fontSize: (labelStyle.fontSize ?? 12) * 0.95,
    );
    for (final duck in world.shownDucks) {
      if (!duck.asleep) continue;
      final s = duck.scale;
      final top = duck.position.translate(
        duck.facing * (duck.animal.head.dx + 6) * s,
        -(duck.animal.head.dy - 6) * s,
      );
      final rise = world.animate ? (world.time * 0.5 + duck.id.hashCode % 7 / 7) % 1 : 0.3;
      // No halo: on the night's wash, Ink's page-coloured halo would glare.
      text
          .get(p.style == AppStyle.lab ? 'Zz' : 'z', style)
          .paint(canvas, top.translate(rise * 6, -rise * 10));
    }
  }

  static double _smooth(double a, double b, double x) {
    final t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    return t * t * (3 - 2 * t);
  }

  /// Paints [s] at [at]: its top-left corner, or the middle of its top
  /// ([centred]) or bottom ([centred] and [above]) edge.
  void _text(
    Canvas canvas,
    String s,
    Offset at,
    TextStyle style, {
    bool centred = false,
    bool above = false,
  }) {
    final painter = text.get(s, style);
    at = at.translate(centred ? -painter.width / 2 : 0, above ? -painter.height : 0);
    if (p.style == AppStyle.ink) {
      // A halo in the page colour keeps the label readable over anything.
      text.get(s, style, halo: p.ground).paint(canvas, at);
    }
    painter.paint(canvas, at);
  }

  FarmPalette get p => palette;

  static final _faded = Paint()..color = const Color(0x73000000);

  /// Generously around everything [_duck] draws for [duck]: its shadow or
  /// ripple, legs, a raised head, a hop out of the egg.
  static Rect _bounds(FarmDuck duck) {
    final s = duck.scale * 1.4;
    final a = duck.animal;
    final half = a.width * 0.85 + 12;
    return Rect.fromLTRB(
      duck.position.dx - half * s,
      duck.position.dy - (a.head.dy + 24) * s,
      duck.position.dx + half * s,
      duck.position.dy + 16 * s,
    );
  }

  /// Shadows fall west in the morning and east in the evening, and grow
  /// long as the sun gets low.
  double get _shadowShift => (world.sky.sun - 0.5) * -0.5;
  double get _shadowStretch => 1 + (world.sky.sun - 0.5).abs() * 0.8;

  void _duck(Canvas canvas, FarmDuck duck) {
    final (colour, shade) = p.family(world.familyIndexOf(duck.run));
    final phase = (duck.id.hashCode % 628) / 100;
    final lift = duck.id == world.selectedId && p.style != AppStyle.lab ? 1.08 : 1.0;
    final bump = duck.pop < 1 ? 1 + math.sin(duck.pop * math.pi) * 0.25 : 1.0;
    final strokeWidth = p.style == AppStyle.lab ? 1.2 : 1.0;
    final line = _outlined
        ? (Paint()
            ..color = p.line!
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round)
        : null;
    final fill = Paint();

    canvas
      ..save()
      ..translate(duck.position.dx, duck.position.dy)
      ..scale(duck.scale * duck.pop * bump * lift);
    final half = duck.animal.width / 2;
    if (duck.swimming) {
      final rx = half * 1.25 + math.sin(world.time * 4.8 + phase) * 3;
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(0, -6), width: rx * 2, height: 12),
        Paint()
          ..color = p.ripple.withValues(alpha: 0.8)
          ..style = PaintingStyle.stroke
          ..strokeWidth = p.style == AppStyle.paper ? 1.6 : 1,
      );
    } else {
      canvas.drawOval(
        Rect.fromCenter(
          center: Offset(_shadowShift * half, 0),
          width: half * 2 * _shadowStretch,
          height: 9,
        ),
        fill..color = p.shadow,
      );
    }
    canvas.scale(duck.facing, 1);
    if (duck.animal != FarmAnimal.duck) {
      paintBeast(canvas, p, duck, time: world.time, line: line);
      canvas.restore();
      return;
    }

    if (!duck.swimming && !duck.asleep) {
      for (var i = 0; i < 2; i++) {
        final ph = duck.gait + i * math.pi, hx = -3.0 + i * 5;
        final fx = duck.walking ? hx + math.sin(ph) * 4 : hx;
        final fy = duck.walking ? -math.max(0.0, math.cos(ph)) * 3 : 0.0;
        final legColour = p.style == AppStyle.paper ? (i == 0 ? p.billShade : p.bill) : p.line!;
        canvas.drawLine(
          Offset(hx, -12),
          Offset(fx, fy - 1),
          Paint()
            ..color = legColour
            ..strokeWidth = p.style == AppStyle.paper ? 2.4 : 1.3
            ..strokeCap = StrokeCap.round,
        );
        final foot = _Shapes.foot.shift(Offset(fx - 1, fy));
        canvas.drawPath(foot, fill..color = p.style == AppStyle.paper ? legColour : p.bill);
        if (line != null) canvas.drawPath(foot, line..strokeWidth = 0.8);
      }
      line?.strokeWidth = strokeWidth;
    }

    // The body rocks as it waddles and floats lower when it swims.
    final rock = duck.walking && !duck.swimming ? math.sin(duck.gait) * 5 : 0.0;
    final bob = duck.swimming
        ? 8 + math.sin(world.time * 3.6 + phase) * 0.8
        : duck.asleep
        ? 9.0
        : duck.walking
        ? -math.sin(duck.gait).abs() * 1.4
        : 0.0;
    canvas
      ..save()
      ..translate(0, bob)
      ..translate(0, -12)
      ..rotate(rock * math.pi / 180)
      ..translate(0, 12);
    canvas.drawPath(_Shapes.body, fill..color = colour);
    if (line != null) canvas.drawPath(_Shapes.body, line);
    if (p.style != AppStyle.lab) canvas.drawPath(_Shapes.belly, fill..color = shade);
    canvas.drawPath(_Shapes.wing, fill..color = shade);
    if (line != null) canvas.drawPath(_Shapes.wing, line..strokeWidth = strokeWidth * 0.8);
    line?.strokeWidth = strokeWidth;

    // The head: looks about, tucks down to preen, bobs as it walks.
    var turn = 0.0, hx = 0.0, hy = 0.0;
    if (duck.asleep) {
      // Head tucked onto its back.
      turn = -40;
      hx = -5;
      hy = 6;
    } else if (duck.pose != null) {
      final k = math.sin(math.min(1, duck.poseTime) * math.pi);
      if (duck.pose == DuckPose.look) {
        turn = math.sin(duck.poseTime * 4.8) * 12 * k;
      } else {
        turn = -50 * k;
        hx = -6 * k;
        hy = 6 * k;
      }
    } else if (duck.walking && !duck.swimming) {
      hx = math.sin(duck.gait * 2) * 1.2;
    }
    canvas
      ..save()
      ..translate(hx, hy)
      ..translate(9, -28)
      ..rotate(turn * math.pi / 180)
      ..translate(-9, 28);
    canvas.drawCircle(const Offset(9.5, -41), 9.5, fill..color = colour);
    if (line != null) canvas.drawCircle(const Offset(9.5, -41), 9.5, line);
    canvas.drawPath(_Shapes.neck, fill..color = colour);
    if (line != null) canvas.drawPath(_Shapes.neckSides, line);
    if (p.style == AppStyle.paper) {
      canvas.drawPath(
        _Shapes.shine,
        Paint()
          ..color = Colors.white.withValues(alpha: p.dark ? 0.35 : 0.7)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round,
      );
    }
    canvas.drawPath(_Shapes.bill, fill..color = p.bill);
    if (line != null) canvas.drawPath(_Shapes.bill, line..strokeWidth = strokeWidth * 0.9);
    canvas.drawPath(
      _Shapes.mouth,
      Paint()
        ..color = p.billShade
        ..style = PaintingStyle.stroke
        ..strokeWidth = p.style == AppStyle.ink ? 0.6 : 0.9,
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: const Offset(12.5, -43.5),
        width: 3.8,
        height: duck.blinking ? 0.8 : 5,
      ),
      fill..color = p.eye,
    );
    if (!duck.blinking) {
      canvas.drawCircle(
        const Offset(13.2, -44.4),
        0.7,
        fill..color = p.dark && p.style != AppStyle.paper ? p.ground : Colors.white,
      );
    }
    canvas
      ..restore()
      ..restore()
      ..restore();
  }

  void _egg(Canvas canvas, FarmEgg egg) {
    final i = world.eggs.indexOf(egg);
    final fill = Paint();
    var wobble = 0.0;
    if (world.animate && !egg.crashed) {
      final amp = egg.progress > 0.92
          ? 4 + math.sin(world.time * 54) * 2
          : (math.sin(world.time * 1.8 + i * 2) > 0.6 ? 2.0 : 0.0);
      wobble = math.sin(world.time * 21 + i) * amp;
    }
    canvas
      ..save()
      ..translate(egg.position.dx, egg.position.dy)
      ..rotate(wobble * math.pi / 180)
      ..scale(egg.scale);
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(0, 1), width: 20, height: 6),
      fill..color = p.shadow,
    );
    if (!egg.crashed) {
      const ring = Rect.fromLTRB(-15, -26, 15, 4);
      final ink = p.style == AppStyle.ink;
      canvas
        ..drawOval(
          ring,
          Paint()
            ..color = p.ringTrack
            ..style = PaintingStyle.stroke
            ..strokeWidth = ink ? 1.6 : 2.5,
        )
        ..drawArc(
          ring,
          -math.pi / 2,
          2 * math.pi * egg.progress,
          false,
          Paint()
            ..color = p.accent
            ..style = PaintingStyle.stroke
            ..strokeWidth = ink ? 1.8 : 2.5
            ..strokeCap = StrokeCap.round,
        );
    }
    canvas.drawPath(_Shapes.shell, fill..color = egg.crashed ? p.crashedShell : p.shell);
    if (p.style != AppStyle.lab) {
      canvas.drawPath(
        _Shapes.shellShade,
        fill..color = egg.crashed ? p.crashedShade : p.shellShade,
      );
    }
    if (p.style == AppStyle.paper && !egg.crashed) {
      canvas.drawOval(
        Rect.fromCenter(center: const Offset(-4, -17), width: 4, height: 7),
        fill..color = Colors.white.withValues(alpha: p.dark ? 0.4 : 1),
      );
    }
    if (_outlined) {
      final outline = Paint()
        ..color = egg.crashed && p.style == AppStyle.lab ? p.alert : p.line!
        ..style = PaintingStyle.stroke
        ..strokeWidth = p.style == AppStyle.lab ? 1.1 : 1;
      if (egg.crashed && p.style == AppStyle.ink) {
        drawDashed(canvas, _Shapes.shell, outline, dash: 2.5, gap: 2, key: _Shapes.shell);
      } else {
        canvas.drawPath(_Shapes.shell, outline);
      }
    }
    final crackColour = switch (p.style) {
      AppStyle.paper => p.dark ? p.muted : const Color(0xFF59616B),
      AppStyle.ink => p.line!,
      AppStyle.lab => egg.crashed ? p.alert : p.line!,
    };
    final crack = Paint()
      ..color = crackColour
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..strokeJoin = StrokeJoin.round;
    if (egg.crashed) {
      canvas.drawPath(_Shapes.crack, crack);
    } else if (egg.progress > 0.7) {
      canvas.drawPath(
        _Shapes.hairlines,
        crack
          ..strokeWidth = 0.9
          ..color = crackColour.withValues(alpha: egg.progress > 0.92 ? 1 : 0.45),
      );
    }
    canvas.restore();
  }

  void _shard(Canvas canvas, FarmShard shard) {
    final alpha = (1 - shard.age / FarmShard.life).clamp(0.0, 1.0);
    canvas
      ..save()
      ..translate(shard.position.dx, shard.position.dy)
      ..rotate(shard.age * shard.spin * 300 * math.pi / 180);
    final path = shard.top ? _Shapes.shellTop : _Shapes.shellBottom;
    canvas.drawPath(path, Paint()..color = p.shell.withValues(alpha: alpha));
    if (_outlined) {
      canvas.drawPath(
        path,
        Paint()
          ..color = p.line!.withValues(alpha: alpha)
          ..style = PaintingStyle.stroke,
      );
    }
    canvas.restore();
  }

  /// Lab: the selected duck in a viewfinder, with crosshairs to the edges
  /// and a readout of where it is.
  void _hud(Canvas canvas, Size size) {
    final id = world.selectedId;
    final duck = world.ducks.where((d) => d.id == id).firstOrNull;
    if (duck == null) return;
    final c = duck.centre;
    final r = 30 * duck.scale;
    const arm = 8.0;
    final paint = Paint()
      ..color = p.accent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    canvas.drawPath(
      Path()
        ..moveTo(c.dx - r, c.dy - r + arm)
        ..lineTo(c.dx - r, c.dy - r)
        ..lineTo(c.dx - r + arm, c.dy - r)
        ..moveTo(c.dx + r - arm, c.dy - r)
        ..lineTo(c.dx + r, c.dy - r)
        ..lineTo(c.dx + r, c.dy - r + arm)
        ..moveTo(c.dx + r, c.dy + r - arm)
        ..lineTo(c.dx + r, c.dy + r)
        ..lineTo(c.dx + r - arm, c.dy + r)
        ..moveTo(c.dx - r + arm, c.dy + r)
        ..lineTo(c.dx - r, c.dy + r)
        ..lineTo(c.dx - r, c.dy + r - arm),
      paint,
    );
    drawDashed(
      canvas,
      Path()
        ..moveTo(0, c.dy)
        ..lineTo(c.dx - r - 4, c.dy)
        ..moveTo(c.dx + r + 4, c.dy)
        ..lineTo(size.width, c.dy)
        ..moveTo(c.dx, 0)
        ..lineTo(c.dx, c.dy - r - 4),
      paint..strokeWidth = 0.7,
      dash: 2,
      gap: 3,
    );
    final readout =
        'x${c.dx.round().toString().padLeft(3, '0')} '
        'y${duck.position.dy.round().toString().padLeft(3, '0')} '
        '${formatCount(duck.run.parameterCount)}';
    // Fresh each time: the numbers change every frame.
    final painter = TextPainter(
      text: TextSpan(
        text: readout,
        style: labelStyle.copyWith(color: const Color(0xFF2DD4BF)),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final box = Rect.fromLTWH(10, 10, painter.width + 12, painter.height + 8);
    canvas.drawRRect(
      RRect.fromRectAndRadius(box, const Radius.circular(2)),
      Paint()..color = const Color(0xFF0B0D0F),
    );
    painter
      ..paint(canvas, box.topLeft.translate(6, 4))
      ..dispose();
  }

  @override
  bool shouldRepaint(FarmCreaturesPainter old) =>
      old.world != world ||
      old.palette.style != palette.style ||
      old.palette.dark != palette.dark ||
      old.palette.ground != palette.ground;

  @override
  SemanticsBuilderCallback get semanticsBuilder =>
      (size) => [
        for (final duck in world.shownDucks)
          if (duck.herd case final herd?)
            CustomPainterSemantics(
              key: ValueKey(herd.id),
              rect: Rect.fromCircle(
                center: duck.centre,
                radius: math.max(24, duck.animal.centre * duck.scale + 8),
              ).expandToInclude(world.herdRect(herd)),
              properties: SemanticsProperties(
                label: '${herd.label}, herd of ${herd.size}, best ${duck.run.name}',
                hint: 'Opens the group',
                button: true,
                textDirection: TextDirection.ltr,
                onTap: () => onSelect(herd.id),
              ),
            )
          else
            CustomPainterSemantics(
              key: ValueKey('duck ${duck.id}'),
              rect: Rect.fromCircle(
                center: duck.centre,
                radius: math.max(24, duck.animal.centre * duck.scale),
              ),
              properties: SemanticsProperties(
                label: farmSemanticsLabel(duck.run, animal: duck.animal),
                button: true,
                selected: duck.id == world.selectedId,
                textDirection: TextDirection.ltr,
                onTap: () => onSelect(duck.id),
              ),
            ),
        if (world.openGroup == null && world.eggsLeftOver > 0)
          CustomPainterSemantics(
            key: const ValueKey('more eggs'),
            rect: Rect.fromCircle(center: world.leftOverSlot.translate(0, -10), radius: 20),
            properties: SemanticsProperties(
              label:
                  '${world.eggsLeftOver} more runs training, queued or crashed, in the runs list',
              textDirection: TextDirection.ltr,
            ),
          ),
        for (final egg in world.openGroup == null ? world.nestedEggs : const <FarmEgg>[])
          CustomPainterSemantics(
            key: ValueKey('egg ${egg.id}'),
            rect: Rect.fromCircle(center: egg.centre, radius: 22),
            properties: SemanticsProperties(
              label: farmSemanticsLabel(egg.run),
              button: true,
              selected: egg.id == world.selectedId,
              textDirection: TextDirection.ltr,
              onTap: () => onSelect(egg.id),
            ),
          ),
      ];

  @override
  bool shouldRebuildSemantics(FarmCreaturesPainter oldDelegate) =>
      oldDelegate._version != world.version;
}
