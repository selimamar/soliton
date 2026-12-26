import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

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

abstract final class DuckShapes {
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
