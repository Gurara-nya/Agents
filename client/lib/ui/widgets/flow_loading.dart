import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';

/// A bounded paint surface keeps loading motion independent of the page being prepared.
class FlowLoading extends StatefulWidget {
  const FlowLoading(this.label, {super.key, this.showLabel = true});
  final String label;
  final bool showLabel;

  @override
  State<FlowLoading> createState() => _FlowLoadingState();
}

class _FlowLoadingState extends State<FlowLoading> with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(vsync: this, duration: const Duration(milliseconds: 2200));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _phase.stop();
    } else if (!_phase.isAnimating) {
      _phase.repeat();
    }
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      label: widget.label,
      child: ExcludeSemantics(
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                FlowMark(phase: _phase, start: c.accent, end: c.info),
                if (widget.showLabel)
                  Text(widget.label, style: TextStyle(fontSize: 12, height: 1.5, color: c.textSecondary)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class FlowMark extends StatelessWidget {
  const FlowMark({super.key, required this.phase, required this.start, required this.end});
  final Animation<double> phase;
  final Color start;
  final Color end;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: SizedBox(width: 136, height: 38, child: CustomPaint(painter: _FlowPainter(phase, start, end))),
  );
}

class _FlowPainter extends CustomPainter {
  _FlowPainter(this.phase, this.start, this.end) : super(repaint: phase);
  final Animation<double> phase;
  final Color start;
  final Color end;
  final _guides = <Path>[];
  final _strokes = <List<Offset>>[];
  Size? _size;
  final _paint = Paint()..strokeCap = StrokeCap.round;

  void _layout(Size size) {
    _size = size;
    _guides.clear();
    _strokes.clear();
    for (var lane = 0; lane < 5; lane++) {
      final points = <Offset>[];
      final path = Path();
      for (var i = 0; i <= 64; i++) {
        final t = i / 64;
        final spread = (lane - 2) * (2.3 + 1.8 * math.cos(2 * math.pi * t));
        final y = size.height / 2 + spread + 4.5 * math.sin(t * 2 * math.pi + lane * .36);
        final point = Offset(3 + (size.width - 6) * t, y);
        points.add(point);
        if (i == 0) {
          path.moveTo(point.dx, y);
        } else {
          path.lineTo(point.dx, y);
        }
      }
      _guides.add(path);
      _strokes.add(points);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size != _size) _layout(size);
    for (var i = 0; i < _guides.length; i++) {
      final color = Color.lerp(start, end, i / 4)!;
      _paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = color.withValues(alpha: .22);
      canvas.drawPath(_guides[i], _paint);
      final pos = ((phase.value + .21 * i) % 1) * 64;
      final index = pos.floor();
      final points = _strokes[i];
      final head = Offset.lerp(points[index], points[index + 1], pos - index)!;
      final envelope = math.sin(math.pi * pos / 64);
      _paint
        ..strokeWidth = 1.8
        ..color = color.withValues(alpha: .82 * envelope);
      canvas.drawLine(points[math.max(0, index - 3)], head, _paint);
      _paint.style = PaintingStyle.fill;
      canvas.drawCircle(head, 1.55, _paint);
    }
  }

  @override
  bool shouldRepaint(_FlowPainter old) => old.phase != phase || old.start != start || old.end != end;
}
