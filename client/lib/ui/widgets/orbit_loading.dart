import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';

/// 加载动画「圆桌轨道」：三颗成员色光球沿倾斜的椭圆追逐——经过前方时加速、绕到后方时放慢变小，
/// 于是一会儿聚拢、一会儿散开。和左上角的 [OrbitLogo] 是同一套图形。
///
/// - [OrbitLoading]：整块区域的等待（读取圆桌、打开文件…），光球带拖尾和光晕，下面一行说明。
/// - [OrbitSpinner]：按钮、标签、状态行里的小号，替换系统转圈；给了颜色就画成单色。
/// - 减弱动效时光球停在三角站位，只留缓慢的呼吸。
class OrbitLoading extends StatefulWidget {
  const OrbitLoading(this.label, {super.key, this.showLabel = true});
  final String label;
  final bool showLabel;

  @override
  State<OrbitLoading> createState() => _OrbitLoadingState();
}

class _OrbitLoadingState extends State<OrbitLoading> with SingleTickerProviderStateMixin, _OrbitMotion {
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
                OrbitMark(phase: motion, dark: c.isDark, resting: resting),
                if (widget.showLabel) ...[
                  const SizedBox(height: 4),
                  Text(widget.label, style: TextStyle(fontSize: 12, height: 1.5, color: c.textSecondary)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 小号：按钮里的「保存中」、标签和状态行里的进行中。放在定了尺寸的父级里时跟随父级。
class OrbitSpinner extends StatefulWidget {
  const OrbitSpinner({super.key, this.size = 14, this.color});

  /// 边长（父级给了固定尺寸时以父级为准）。
  final double size;

  /// 单色（主按钮上的白色、状态色…）；不给就用三位成员的颜色。
  final Color? color;

  @override
  State<OrbitSpinner> createState() => _OrbitSpinnerState();
}

class _OrbitSpinnerState extends State<OrbitSpinner> with SingleTickerProviderStateMixin, _OrbitMotion {
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox.square(
      dimension: widget.size,
      child: OrbitMark(phase: motion, dark: context.colors.isDark, small: true, tint: widget.color, resting: resting),
    ),
  );
}

/// 一圈 1.8 秒；减弱动效时改成 2.4 秒一次的呼吸。
const _orbitPeriod = Duration(milliseconds: 1800);
const _breathPeriod = Duration(milliseconds: 2400);

mixin _OrbitMotion<T extends StatefulWidget> on State<T>, TickerProvider {
  late final AnimationController motion = AnimationController(vsync: this, duration: _orbitPeriod);

  /// 减弱动效：光球停在三角站位，只留呼吸。
  bool resting = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = VisualPrefs.reduced(context);
    if (reduced == resting && motion.isAnimating) return;
    resting = reduced;
    motion
      ..duration = reduced ? _breathPeriod : _orbitPeriod
      ..repeat();
  }

  @override
  void dispose() {
    motion.dispose();
    super.dispose();
  }
}

/// 只画图形、不带说明的轨道标志；[phase] 0→1 是一圈（[resting] 时是一次呼吸）。
class OrbitMark extends StatelessWidget {
  const OrbitMark({
    super.key,
    required this.phase,
    required this.dark,
    this.small = false,
    this.tint,
    this.resting = false,
  });

  final Animation<double> phase;
  final bool dark;

  /// 小号：没有拖尾，椭圆更圆，跟随父级尺寸。
  final bool small;
  final Color? tint;
  final bool resting;

  /// 大号的尺寸（[OrbitLoading]、启动画面）。
  static const bigSize = Size(112, 68);

  List<Color> get _colors {
    final t = tint;
    if (t == null) return dark ? brandGradient : brandGradientOnLight;
    return [t, t.withValues(alpha: t.a * .78), t.withValues(alpha: t.a * .58)];
  }

  @override
  Widget build(BuildContext context) {
    final paint = CustomPaint(
      painter: _OrbitLoaderPainter(phase, _colors, dark: dark, small: small, mono: tint != null, resting: resting),
    );
    return RepaintBoundary(child: small ? paint : SizedBox.fromSize(size: bigSize, child: paint));
  }
}

class _OrbitLoaderPainter extends CustomPainter {
  _OrbitLoaderPainter(
    this.phase,
    this.colors, {
    required this.dark,
    required this.small,
    required this.mono,
    required this.resting,
  }) : super(repaint: phase);

  final Animation<double> phase;
  final List<Color> colors;
  final bool dark;
  final bool small;
  final bool mono;
  final bool resting;

  static const _tilt = -0.32;
  static const _trail = 6;
  static const _trailStep = 0.014;

  final _ring = Paint()..style = PaintingStyle.stroke;
  final _fill = Paint();
  final _glow = Paint();
  Size? _laidOut;
  double _glowSigma = 0;

  /// 前快后慢：经过前方（下方）时角速度最大，绕到后方时几乎停住。
  static double _angle(double p) => 2 * math.pi * p + .9 * math.sin(2 * math.pi * p) + math.pi / 2;

  void _layout(Size size, double rx) {
    _laidOut = size;
    final ringAlpha = mono ? .3 : (dark ? .32 : .45);
    _ring
      ..strokeWidth = small ? (size.width < 12 ? .8 : 1) : 1.3
      ..shader = ui.Gradient.linear(
        Offset(-rx, 0),
        Offset(rx, 0),
        [for (final c in colors) c.withValues(alpha: c.a * ringAlpha)],
        const [0, .5, 1],
      );
    _glowSigma = small ? (size.width < 12 ? 0 : 1.2) : (dark ? 5 : 3);
    if (_glowSigma > 0) _glow.maskFilter = MaskFilter.blur(BlurStyle.normal, _glowSigma);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;
    final rx = math.min(w, h * 2.2) * (small ? .42 : .38);
    final ry = rx * (small ? .62 : .42);
    if (size != _laidOut) _layout(size, rx);

    canvas.save();
    canvas.translate(w / 2, h / 2);
    canvas.rotate(_tilt);
    // 不到 11 像素时只留光球：轨道线和光球挤在一起反而看不清。
    if (w >= 11) canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: rx * 2, height: ry * 2), _ring);

    final t = phase.value;
    // 呼吸：0→1→0。
    final breath = resting ? .5 - .5 * math.cos(2 * math.pi * t) : 1.0;
    final base = small ? math.max(1.5, w * .105) : math.max(3.0, w * .035);
    final orbs = [
      for (var i = 0; i < 3; i++) (i, resting ? math.pi / 2 + 2 * math.pi * i / 3 : _angle((t + i / 3) % 1)),
    ]..sort((a, b) => math.sin(a.$2).compareTo(math.sin(b.$2)));

    for (final (i, a) in orbs) {
      final color = colors[i];
      if (!small && !resting) {
        // 拖尾：前方跑得快，影子拉开；后方慢，影子叠在光球下面看不见。
        for (var k = _trail; k >= 1; k--) {
          final ta = _angle((t + i / 3 - k * _trailStep) % 1);
          final td = math.sin(ta);
          _fill.color = color.withValues(alpha: color.a * (dark ? .16 : .12) * (1 - k / (_trail + 1)));
          canvas.drawCircle(
            Offset(rx * math.cos(ta), ry * td),
            base * (.7 + .3 * (td + 1) / 2) * (1 - k * .06),
            _fill,
          );
        }
      }
      final d = math.sin(a);
      final depth = (d + 1) / 2;
      final center = Offset(rx * math.cos(a), ry * d);
      final alpha = (.55 + .45 * depth) * (resting ? .6 + .4 * breath : 1);
      final r = base * (.72 + .42 * depth) * (resting ? .94 + .1 * breath : 1);
      if (_glowSigma > 0) {
        _glow.color = color.withValues(alpha: color.a * alpha * (dark ? .7 : .5));
        canvas.drawCircle(center, r * 1.25, _glow);
      }
      _fill.color = color.withValues(alpha: color.a * alpha);
      canvas.drawCircle(center, r, _fill);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OrbitLoaderPainter old) =>
      old.phase != phase ||
      !listEquals(old.colors, colors) ||
      old.dark != dark ||
      old.small != small ||
      old.mono != mono ||
      old.resting != resting;
}
