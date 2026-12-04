import 'dart:math' as math;

import 'package:flutter/widgets.dart';

const _liquidImpact = .34;
const _liquidRise = .46;

double _unit(double x) => x.clamp(0.0, 1.0);
double _smooth(double x) {
  final t = _unit(x);
  return t * t * (3 - 2 * t);
}

/// The filled silhouette of the falling stream, droplets, and rising pool.
/// All closed contours wind in the same direction so their overlap stays filled.
Path liquidRevealPath(Size size, Offset origin, double progress) {
  final path = Path();
  if (progress <= 0 || size.isEmpty) return path;
  if (progress >= 1) return path..addRect(Offset.zero & size);

  final width = size.width;
  final height = size.height;
  final edge = math.min(width * .25, 10.0);
  final x = origin.dx.clamp(edge, width - edge);
  final y = origin.dy.clamp(0.0, height);
  final unit = (width * .028).clamp(9.0, 18.0);
  final fall = _unit(progress / _liquidImpact);
  final rise = _smooth((progress - _liquidRise) / (1 - _liquidRise));
  final fade = 1 - _smooth((progress - .90) / .10);
  final impactAge = math.max(0.0, progress - _liquidImpact);
  final spread = _smooth(impactAge / .24);
  final splashWidth = unit * 3.2 * _smooth(impactAge / .07);
  final left = math.max(-1.0, x - (x + 1) * spread - splashWidth);
  final right = math.min(width + 1, x + (width + 1 - x) * spread + splashWidth);
  final poolHeight =
      height * (1 - rise) - unit * 2.1 * spread * (1 - rise) - 2 * rise;
  final amplitude = math.min(unit * 1.7, (right - left) * .09) * fade;
  final rippleAge = _unit(impactAge / .27);
  final rippleRadius = width * .56 * rippleAge;
  final reboundHeight =
      unit * 5.6 * math.sin(math.pi * rippleAge) * (1 - rippleAge);
  final rippleHeight = unit * 2.4 * _smooth(impactAge / .04) * (1 - rippleAge);

  double top(double px) {
    final phase = px / width * math.pi * 5 - progress * 36;
    final wave = math.sin(phase) * .68 + math.sin(phase * .53 + 1.1) * .32;
    final distance = (px - x).abs();
    final reboundDistance = distance / (unit * 1.6);
    final rippleDistance =
        (distance - rippleRadius) / (unit * (1.8 + rippleAge));
    final rebound =
        reboundHeight * math.exp(-reboundDistance * reboundDistance);
    final ripples = rippleHeight * math.exp(-rippleDistance * rippleDistance);
    return poolHeight + amplitude * wave - rebound - ripples;
  }

  final span = height - y;
  final tip = y + span * fall * fall;
  final surface = top(x);
  final gap = surface - y;
  if (tip > y && gap > 0) {
    // Keep the stream attached to its source and taper as the pool meets it.
    final end = math.min(tip, surface + unit * .8);
    final distance = end - y;
    final thinning = _smooth(gap / (unit * 5));
    final neck = unit * (.69 + .11 * math.sin(progress * 48)) * thinning;
    final head = math.min(unit * 1.12 * thinning, distance * .55);
    final shoulder = end - math.min(head * .95, distance * .42);
    final sway = math.sin(progress * 26) * unit * .72 * thinning;
    path
      ..moveTo(x + neck, y)
      ..cubicTo(
        x + neck + sway,
        y + distance * .32,
        x + head - sway,
        end - distance * .26,
        x + head,
        shoulder,
      )
      ..quadraticBezierTo(x + head, end, x, end)
      ..quadraticBezierTo(x - head, end, x - head, shoulder)
      ..cubicTo(
        x - head - sway,
        end - distance * .26,
        x - neck + sway,
        y + distance * .32,
        x - neck,
        y,
      )
      ..close();
  }

  // Detached drops travel faster than the tapering main stream.
  for (var i = 0; i < 4; i++) {
    final t = (progress - .035 - i * .042) / .32;
    if (t <= 0 || t >= 1) continue;
    final dy = y + span * t * t;
    if (dy >= surface) continue;
    final radius = unit * (.15 + .09 * (i % 3)) * math.sin(math.pi * t);
    path.addOval(
      Rect.fromCenter(
        center: Offset(x + math.sin(t * 5 + i * 2) * unit * (1 + i * .2), dy),
        width: radius * 2,
        height: radius * (2.4 + t),
      ),
    );
  }

  if (impactAge == 0) return path;

  final pool = Path()..moveTo(left, top(left));
  final segments = ((right - left) / (unit * 1.2)).ceil().clamp(8, 72);
  final step = (right - left) / segments;
  for (var i = 0; i < segments; i++) {
    final a = left + step * i;
    final b = a + step;
    final startSlope = (top(a + 1) - top(a - 1)) / 2;
    final endSlope = (top(b + 1) - top(b - 1)) / 2;
    pool.cubicTo(
      a + step / 3,
      top(a) + startSlope * step / 3,
      b - step / 3,
      top(b) - endSlope * step / 3,
      b,
      top(b),
    );
  }
  pool
    ..lineTo(right, height + 2)
    ..lineTo(left, height + 2)
    ..close();

  // Drops launch from the same impact point as the spreading wave.
  for (var i = 0; i < 9; i++) {
    final t = (impactAge - i * .002) / (.162 + i * .006);
    if (t <= 0 || t >= 1) continue;
    final direction = i.isEven ? -1 : 1;
    final available = direction < 0 ? x : width - x;
    final travel = math.min(available * .9, unit * (3.1 + i * .9));
    final px = x + direction * travel * t;
    final py = height - unit * (3.1 + i * .42) * 4 * t * (1 - t);
    final radius = unit * (.19 + i % 3 * .12) * (1 - t);
    if (py < top(px)) {
      pool.addOval(
        Rect.fromCenter(
          center: Offset(px, py),
          width: radius * 2,
          height: radius * 2.5,
        ),
      );
    }
  }
  return Path.combine(PathOperation.union, path, pool);
}
