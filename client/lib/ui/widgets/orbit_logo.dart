import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';

/// 品牌标志：三颗成员色的光球绕核心运行（Astra / Carbon / Sol）。
class OrbitLogo extends StatefulWidget {
  const OrbitLogo({super.key, this.size = 28, this.speed = 1.0});
  final double size;
  final double speed;

  @override
  State<OrbitLogo> createState() => _OrbitLogoState();
}

class _OrbitLogoState extends State<OrbitLogo> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(seconds: 16));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.stop();
      _c.value = 0.18;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _OrbitPainter(_c, context.colors.isDark, widget.speed),
      ),
    );
  }
}

class _OrbitPainter extends CustomPainter {
  _OrbitPainter(this.anim, this.dark, this.speed) : super(repaint: anim);
  final Animation<double> anim;
  final bool dark;
  final double speed;

  static const _tilt = -0.34;
  static const _squash = 0.44;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final s = size.shortestSide;
    final radius = s * 0.36;
    final t = anim.value * math.pi * 2 * speed;

    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(_tilt);
    final orbit = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(0.8, s * 0.018)
      ..shader = LinearGradient(
        colors: [for (final g in brandGradient) g.withValues(alpha: dark ? 0.38 : 0.55)],
      ).createShader(
        Rect.fromCenter(center: Offset.zero, width: radius * 2, height: radius * 2 * _squash),
      );
    canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: radius * 2, height: radius * 2 * _squash), orbit);
    canvas.restore();

    final orbs = <(Color, double, double)>[
      (brandGradient[0], 1.0, 0.0),
      (brandGradient[1], 1.0, math.pi * 2 / 3),
      (brandGradient[2], 1.0, math.pi * 4 / 3),
    ];
    final placed = <(Offset, double, Color)>[];
    for (final (color, sp, phase) in orbs) {
      final a = t * sp + phase;
      final local = Offset(radius * math.cos(a), radius * _squash * math.sin(a));
      final rotated = Offset(
        local.dx * math.cos(_tilt) - local.dy * math.sin(_tilt),
        local.dx * math.sin(_tilt) + local.dy * math.cos(_tilt),
      );
      placed.add((c + rotated, math.sin(a), color));
    }
    placed.sort((a, b) => a.$2.compareTo(b.$2));

    void orb(Offset p, double depth, Color color) {
      final r = s * 0.085 * (0.82 + 0.28 * (depth + 1) / 2);
      canvas.drawCircle(
        p,
        r * 2.1,
        Paint()
          ..color = color.withValues(alpha: 0.35)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 1.2),
      );
      canvas.drawCircle(p, r, Paint()..color = Color.lerp(color, Colors.white, 0.25)!);
    }

    for (final (p, depth, color) in placed) {
      if (depth < 0) orb(p, depth, color);
    }

    final core = s * 0.14;
    canvas.drawCircle(
      c,
      core * 2.2,
      Paint()
        ..color = (dark ? Colors.white : const Color(0xFF6366F1)).withValues(alpha: dark ? 0.12 : 0.14)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, core),
    );
    canvas.drawCircle(
      c,
      core,
      Paint()
        ..shader = const SweepGradient(colors: [...brandGradient, Color(0xFFB09BFF)])
            .createShader(Rect.fromCircle(center: c, radius: core)),
    );
    canvas.drawCircle(c, core * 0.45, Paint()..color = Colors.white.withValues(alpha: 0.85));

    for (final (p, depth, color) in placed) {
      if (depth >= 0) orb(p, depth, color);
    }
  }

  @override
  bool shouldRepaint(_OrbitPainter old) => old.dark != dark || old.speed != speed;
}
