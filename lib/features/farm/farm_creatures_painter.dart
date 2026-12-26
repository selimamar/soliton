import 'dart:math' as math;
import 'dart:typed_data' show Float32List;
import 'dart:ui' show PointMode;

import 'package:flutter/semantics.dart' show SemanticsProperties;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../shared/formatters.dart';
import 'farm_beasts.dart';
import 'farm_palette.dart';
import 'farm_settings.dart';
import 'farm_sky.dart';
import 'farm_world.dart';
import 'farm_drawing.dart';
import 'farm_labels.dart';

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
        final foot = DuckShapes.foot.shift(Offset(fx - 1, fy));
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
    canvas.drawPath(DuckShapes.body, fill..color = colour);
    if (line != null) canvas.drawPath(DuckShapes.body, line);
    if (p.style != AppStyle.lab) canvas.drawPath(DuckShapes.belly, fill..color = shade);
    canvas.drawPath(DuckShapes.wing, fill..color = shade);
    if (line != null) canvas.drawPath(DuckShapes.wing, line..strokeWidth = strokeWidth * 0.8);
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
    canvas.drawPath(DuckShapes.neck, fill..color = colour);
    if (line != null) canvas.drawPath(DuckShapes.neckSides, line);
    if (p.style == AppStyle.paper) {
      canvas.drawPath(
        DuckShapes.shine,
        Paint()
          ..color = Colors.white.withValues(alpha: p.dark ? 0.35 : 0.7)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round,
      );
    }
    canvas.drawPath(DuckShapes.bill, fill..color = p.bill);
    if (line != null) canvas.drawPath(DuckShapes.bill, line..strokeWidth = strokeWidth * 0.9);
    canvas.drawPath(
      DuckShapes.mouth,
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
    canvas.drawPath(DuckShapes.shell, fill..color = egg.crashed ? p.crashedShell : p.shell);
    if (p.style != AppStyle.lab) {
      canvas.drawPath(
        DuckShapes.shellShade,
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
        drawDashed(canvas, DuckShapes.shell, outline, dash: 2.5, gap: 2, key: DuckShapes.shell);
      } else {
        canvas.drawPath(DuckShapes.shell, outline);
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
      canvas.drawPath(DuckShapes.crack, crack);
    } else if (egg.progress > 0.7) {
      canvas.drawPath(
        DuckShapes.hairlines,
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
    final path = shard.top ? DuckShapes.shellTop : DuckShapes.shellBottom;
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
      // Standing still, nothing else would show new runs or progress.
      old._version != _version ||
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
