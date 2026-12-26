import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import 'farm_palette.dart';
import 'farm_sky.dart';
import 'farm_world.dart';
import 'farm_drawing.dart';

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
