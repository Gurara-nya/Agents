import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';

/// 环境流场：缓慢漂移的极光色团 + 沿向量场流动的细线粒子。
///
/// 群里越忙，流速越快，颜色向正在工作的成员靠拢；减弱动效时停在静态一帧。
class AmbientBackground extends StatefulWidget {
  const AmbientBackground({super.key, required this.mood, this.intensity = 1.0});

  final ValueListenable<AmbientMood> mood;

  /// 连接页更活跃一些，工作区更安静。
  final double intensity;

  @override
  State<AmbientBackground> createState() => _AmbientBackgroundState();
}

class _AmbientBackgroundState extends State<AmbientBackground> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final _repaint = ValueNotifier<int>(0);
  final _field = _FlowField();
  Duration _last = Duration.zero;
  double _time = 40;
  double _energy = 0.14;
  final List<Color> _colors = List.of(brandGradient);
  Size _size = Size.zero;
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
    if (dt <= 0 || dt > 0.1) dt = 1 / 60;
    final target = widget.mood.value;
    final k = 1 - math.exp(-dt * 1.4);
    _energy += ((target.energy * widget.intensity).clamp(0.0, 1.2) - _energy) * k;
    for (var i = 0; i < _colors.length; i++) {
      final want = target.colors.isEmpty ? brandGradient[i] : target.colors[i % target.colors.length];
      _colors[i] = Color.lerp(_colors[i], want, k * 0.8)!;
    }
    _time += dt * (0.32 + _energy * 1.05);
    _field.step(dt, _size, _time, _energy);
    _repaint.value++;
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
      child: LayoutBuilder(
        builder: (context, constraints) {
          _size = constraints.biggest;
          return CustomPaint(
            size: _size,
            painter: _AmbientPainter(this),
            isComplex: true,
            willChange: !_reduced,
          );
        },
      ),
    );
  }
}

class _AmbientPainter extends CustomPainter {
  _AmbientPainter(this.s) : super(repaint: s._repaint);
  final _AmbientBackgroundState s;

  static final _blob = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = s._bg);
    final t = s._time;
    final e = s._energy;
    final dark = s._dark;
    final span = math.max(size.width, size.height);

    // 极光色团
    for (var i = 0; i < 4; i++) {
      final ph = i * 2.17;
      final cx = size.width * (0.5 + 0.44 * math.sin(t * 0.11 + ph) * math.cos(t * 0.067 + ph * 0.5));
      final cy = size.height * (0.5 + 0.42 * math.cos(t * 0.089 + ph * 1.3));
      final r = span * (0.40 + 0.08 * math.sin(t * 0.17 + ph));
      final color = s._colors[i % s._colors.length];
      final a = (dark ? 0.15 : 0.11) * (0.8 + e * 0.55);
      final center = Offset(cx, cy);
      _blob.shader = ui.Gradient.radial(
        center,
        r,
        [color.withValues(alpha: a.clamp(0.0, 0.32)), color.withValues(alpha: 0)],
      );
      canvas.drawCircle(center, r, _blob);
    }

    // 流线
    if (!s._reduced) s._field.paint(canvas, s._colors, dark, e);

    // 暗角
    _blob.shader = ui.Gradient.radial(
      size.center(Offset.zero),
      span * 0.75,
      [Colors.transparent, s._deep.withValues(alpha: dark ? 0.7 : 0.35)],
      const [0.45, 1.0],
    );
    canvas.drawRect(rect, _blob);
    _blob.shader = null;
  }

  @override
  bool shouldRepaint(_AmbientPainter oldDelegate) => false;
}

class _Particle {
  _Particle(this.trail);
  final int trail;
  late final Float32List hx = Float32List(trail);
  late final Float32List hy = Float32List(trail);
  int head = 0;
  int len = 0;
  double x = 0, y = 0, age = 0, life = 1, clock = 0;
  int color = 0;

  void spawn(math.Random rng, Size size) {
    x = rng.nextDouble() * size.width;
    y = rng.nextDouble() * size.height;
    age = 0;
    life = 5 + rng.nextDouble() * 9;
    clock = 0;
    len = 0;
    head = 0;
    color = rng.nextInt(3);
  }

  void push() {
    hx[head] = x;
    hy[head] = y;
    head = (head + 1) % trail;
    if (len < trail) len++;
  }

  /// 第 k 个历史点（0 为最旧）。
  double px(int k) => hx[(head - len + k + trail * 2) % trail];
  double py(int k) => hy[(head - len + k + trail * 2) % trail];
}

class _FlowField {
  static const _trail = 18;
  final _rng = math.Random(7);
  final List<_Particle> _ps = [];
  final _paint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeWidth = 1.25;

  double _angle(double x, double y, double t) =>
      math.sin(x * 0.0024 + t * 0.31) * 1.7 +
      math.cos(y * 0.0029 - t * 0.23) * 1.5 +
      math.sin((x - y) * 0.0011 + t * 0.13) * 1.1;

  void step(double dt, Size size, double t, double energy) {
    if (size.isEmpty) return;
    final target = (size.width * size.height / 9500).clamp(36, 150).toInt();
    while (_ps.length < target) {
      _ps.add(_Particle(_trail)..spawn(_rng, size));
    }
    if (_ps.length > target) _ps.removeRange(target, _ps.length);
    final speed = 16 + energy * 62;
    for (final p in _ps) {
      final a = _angle(p.x, p.y, t);
      p.x += math.cos(a) * speed * dt;
      p.y += math.sin(a) * speed * dt;
      p.age += dt;
      p.clock += dt;
      if (p.clock >= 0.05) {
        p.clock = 0;
        p.push();
      }
      final out = p.x < -40 || p.y < -40 || p.x > size.width + 40 || p.y > size.height + 40;
      if (out || p.age > p.life) p.spawn(_rng, size);
    }
  }

  void paint(Canvas canvas, List<Color> colors, bool dark, double energy) {
    final base = (dark ? 0.11 : 0.08) + energy * (dark ? 0.16 : 0.1);
    for (var ci = 0; ci < 3; ci++) {
      final color = colors[ci % colors.length];
      for (var seg = 0; seg < _trail; seg++) {
        // seg == _trail - 1 表示从最后一个采样点连到当前位置。
        final pts = <double>[];
        for (final p in _ps) {
          if (p.color != ci) continue;
          final n = p.len;
          if (seg < _trail - 1) {
            final k = seg - (_trail - n);
            if (k < 0 || k + 1 >= n) continue;
            pts
              ..add(p.px(k))
              ..add(p.py(k))
              ..add(p.px(k + 1))
              ..add(p.py(k + 1));
          } else {
            if (n == 0) continue;
            pts
              ..add(p.px(n - 1))
              ..add(p.py(n - 1))
              ..add(p.x)
              ..add(p.y);
          }
        }
        if (pts.isEmpty) continue;
        final f = (seg + 1) / _trail;
        _paint.color = color.withValues(alpha: (base * math.pow(f, 1.6)).clamp(0.0, 0.5));
        canvas.drawRawPoints(ui.PointMode.lines, Float32List.fromList(pts), _paint);
      }
    }
  }
}
