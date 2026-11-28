import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';

/// 窗口“壁纸”：四团极柔和的色场停在窗口边缘（侧栏和右栏玻璃的背后），
/// 中间保持安静，方便阅读消息。
///
/// 成员工作时色场缓慢呼吸并向工作中的成员颜色靠拢；减弱动效时静止。
/// 色场变化很慢，所以重绘限制在约 24 帧，节省 GPU（玻璃层每次重绘都要重新模糊）。
class AmbientBackground extends StatefulWidget {
  const AmbientBackground({super.key, required this.mood, this.intensity = 1.0});

  final ValueListenable<AmbientMood> mood;

  /// 连接页更鲜明一些，工作区更安静。
  final double intensity;

  @override
  State<AmbientBackground> createState() => _AmbientBackgroundState();
}

const _restColors = [Color(0xFF8B6CFF), Color(0xFF1FC8B0), Color(0xFFFF9E57), Color(0xFF2F7BFF)];

class _AmbientBackgroundState extends State<AmbientBackground> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final _repaint = ValueNotifier<int>(0);
  Duration _last = Duration.zero;
  double _sinceFrame = 0;
  double _time = 13;
  double _energy = 0.15;
  final List<Color> _colors = List.of(_restColors);
  bool _reduced = false;

  Color _bg = AppColors.dark.bg;
  Color _deep = AppColors.dark.bgDeep;
  bool _dark = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = VisualPrefs.reduced(context);
    if (_reduced) {
      if (_ticker.isActive) _ticker.stop();
      _repaint.value++;
    } else if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  void _tick(Duration elapsed) {
    var dt = (elapsed - _last).inMicroseconds / 1e6;
    _last = elapsed;
    if (dt <= 0 || dt > 0.2) dt = 1 / 60;
    final target = widget.mood.value;
    final k = 1 - math.exp(-dt * 0.9);
    _energy += ((target.energy * widget.intensity).clamp(0.0, 1.0) - _energy) * k;
    for (var i = 0; i < _colors.length; i++) {
      // 有成员在工作时，前两团颜色换成工作中成员的颜色，其余保持品牌色。
      final want = (target.colors.isNotEmpty && i < 2 && _energy > 0.3)
          ? Color.lerp(_restColors[i], target.colors[i % target.colors.length], 0.75)!
          : _restColors[i];
      _colors[i] = Color.lerp(_colors[i], want, k * 0.6)!;
    }
    _time += dt * (0.6 + _energy * 1.2);
    _sinceFrame += dt;
    if (_sinceFrame >= 1 / 24) {
      _sinceFrame = 0;
      _repaint.value++;
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    _bg = c.bg;
    _deep = c.bgDeep;
    _dark = c.isDark;
    return RepaintBoundary(
      child: CustomPaint(
        painter: _WallpaperPainter(this),
        isComplex: true,
        willChange: !_reduced,
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _WallpaperPainter extends CustomPainter {
  _WallpaperPainter(this.s) : super(repaint: s._repaint);
  final _AmbientBackgroundState s;

  static final _paint = Paint();

  // 四团色场的锚点：左上、左下、右上、右下，靠近侧栏和右栏。
  static const _anchors = [Offset(0.08, 0.12), Offset(0.12, 0.92), Offset(0.95, 0.1), Offset(0.9, 0.95)];
  static const _periods = [47.0, 61.0, 53.0, 71.0];

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final dark = s._dark;
    _paint.shader = ui.Gradient.linear(rect.topCenter, rect.bottomCenter, [s._bg, s._deep]);
    canvas.drawRect(rect, _paint);

    final t = s._time;
    final e = s._energy;
    final span = math.max(size.width, size.height);
    for (var i = 0; i < 4; i++) {
      final a = _anchors[i];
      final w = 2 * math.pi / _periods[i];
      final drift = Offset(math.sin(t * w + i * 1.7) * 0.05, math.cos(t * w * 0.8 + i) * 0.05);
      final center = Offset((a.dx + drift.dx) * size.width, (a.dy + drift.dy) * size.height);
      final breathe = 1 + math.sin(t * 0.9 + i * 2.1) * 0.08 * e;
      final r = span * (i < 2 ? 0.46 : 0.4) * breathe;
      final alpha = ((dark ? 0.15 : 0.11) + e * (dark ? 0.08 : 0.05)) * (i == 3 ? 0.8 : 1);
      final color = s._colors[i];
      _paint.shader = ui.Gradient.radial(
        center,
        r,
        [color.withValues(alpha: alpha), color.withValues(alpha: alpha * 0.35), color.withValues(alpha: 0)],
        const [0, 0.45, 1],
      );
      canvas.drawCircle(center, r, _paint);
    }

    // 中间的安静区：压低色彩，保证消息可读。
    _paint.shader = ui.Gradient.radial(
      Offset(size.width * 0.52, size.height * 0.5),
      span * 0.55,
      [s._bg.withValues(alpha: dark ? 0.85 : 0.8), s._bg.withValues(alpha: 0)],
      const [0.15, 1],
    );
    canvas.drawRect(rect, _paint);
    _paint.shader = null;
  }

  @override
  bool shouldRepaint(_WallpaperPainter oldDelegate) => false;
}
