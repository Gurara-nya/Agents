import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';

/// Repaint only the thin border. The field, selection and glass stay cached.
class UltraRim extends StatefulWidget {
  const UltraRim({super.key});

  @override
  State<UltraRim> createState() => _UltraRimState();
}

class _UltraRimState extends State<UltraRim> with DecorTickerProviderStateMixin {
  late final _phase = AnimationController(vsync: this, duration: const Duration(seconds: 9));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = context.colors.ultra > 0 && !VisualPrefs.reduced(context);
    if (active && !_phase.isAnimating) _phase.repeat();
    if (!active && _phase.isAnimating) _phase.stop();
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (c.ultra == 0) return const SizedBox.shrink();
    return IgnorePointer(
      child: RepaintBoundary(child: CustomPaint(painter: _Spectrum(_phase, c.ultra * (c.isDark ? .85 : .67)))),
    );
  }
}

class _Spectrum extends CustomPainter {
  _Spectrum(this.phase, this.strength) : super(repaint: phase);

  final Animation<double> phase;
  final double strength;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final shape = RRect.fromRectAndRadius(rect.deflate(.75), const Radius.circular(Radii.panel));
    final wave = math.sin(2 * math.pi * phase.value) * .46;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.35
      ..shader = LinearGradient(
        begin: Alignment(-1.45 + wave, -.5),
        end: Alignment(1.45 + wave, .5),
        colors: [
          const Color(0xFF67E3CF).withValues(alpha: strength),
          const Color(0xFF688DFF).withValues(alpha: strength * .65),
          const Color(0xFFCFA3FF).withValues(alpha: strength),
          const Color(0xFFFF81CB).withValues(alpha: strength * .6),
          const Color(0xFF7B93FF).withValues(alpha: strength),
        ],
      ).createShader(rect);
    canvas.drawRRect(shape, paint);
  }

  @override
  bool shouldRepaint(_Spectrum oldDelegate) => strength != oldDelegate.strength || phase != oldDelegate.phase;
}
