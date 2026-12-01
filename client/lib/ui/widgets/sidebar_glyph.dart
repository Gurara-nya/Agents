import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';

/// 侧栏开关图标（仿 SF Symbols 的 sidebar.left / sidebar.right）：圆角窗口 + 一侧的栏位。
/// 面板展开时栏位填充，收起时只剩轮廓，切换时平滑过渡。
class SidebarGlyph extends StatelessWidget {
  const SidebarGlyph({super.key, required this.color, this.right = false, this.shown = false, this.size = 18});

  final Color color;

  /// 右侧栏（协作面板）；否则是左侧栏。
  final bool right;

  /// 面板当前是否展开。
  final bool shown;
  final double size;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(end: shown ? 1 : 0),
      duration: Motion.medium,
      curve: Motion.standard,
      builder: (context, t, _) => CustomPaint(
        size: Size.square(size),
        painter: _SidebarGlyphPainter(color: color, right: right, fill: t),
      ),
    );
  }
}

class _SidebarGlyphPainter extends CustomPainter {
  const _SidebarGlyphPainter({required this.color, required this.right, required this.fill});

  final Color color;
  final bool right;
  final double fill;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = math.max(1.3, w * 0.083);
    final frame = Rect.fromLTWH(w * 0.08, h * 0.17, w * 0.84, h * 0.66);
    final rrect = RRect.fromRectAndRadius(frame.deflate(stroke / 2), Radius.circular(h * 0.15));
    final pane = frame.width * 0.34;
    final split = right ? frame.right - pane : frame.left + pane;
    final paneRect = right
        ? Rect.fromLTRB(split, frame.top, frame.right, frame.bottom)
        : Rect.fromLTRB(frame.left, frame.top, split, frame.bottom);

    if (fill > 0.01) {
      canvas
        ..save()
        ..clipRRect(rrect)
        ..drawRect(paneRect, Paint()..color = color.withValues(alpha: 0.32 * fill))
        ..restore();
    }

    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    canvas
      ..drawRRect(rrect, line)
      ..drawLine(Offset(split, frame.top + stroke / 2), Offset(split, frame.bottom - stroke / 2), line);

    // 栏位里的两条短横线（列表的意思）。
    final rows = Paint()
      ..color = color.withValues(alpha: 0.75)
      ..strokeWidth = stroke * 0.8
      ..strokeCap = StrokeCap.round;
    final inset = pane * 0.3;
    final x0 = (right ? split : frame.left) + inset;
    final x1 = (right ? frame.right : split) - inset;
    for (final fy in const [0.36, 0.56]) {
      final y = frame.top + frame.height * fy;
      canvas.drawLine(Offset(x0, y), Offset(x1, y), rows);
    }
  }

  @override
  bool shouldRepaint(_SidebarGlyphPainter old) => old.color != color || old.right != right || old.fill != fill;
}
