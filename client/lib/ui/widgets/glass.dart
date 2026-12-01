import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/platform.dart';
import '../../core/theme.dart';

/// 饱和度矩阵：玻璃后面的颜色在模糊后会变灰，提一点饱和度让它保持“通透有色”。
List<double> _saturation(double s) {
  const lr = 0.2126, lg = 0.7152, lb = 0.0722;
  final sr = (1 - s) * lr, sg = (1 - s) * lg, sb = (1 - s) * lb;
  return [
    sr + s, sg, sb, 0, 0, //
    sr, sg + s, sb, 0, 0,
    sr, sg, sb + s, 0, 0,
    0, 0, 0, 1, 0,
  ];
}

ui.ImageFilter glassFilter({double blur = 26, double saturation = 1.7}) => ui.ImageFilter.compose(
      outer: ui.ColorFilter.matrix(_saturation(saturation)),
      inner: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur, tileMode: TileMode.mirror),
    );

/// Liquid Glass 材质：背景模糊 + 饱和度提升 + 半透明底色 + 镜面高光边 + 柔和投影。
///
/// [interactive] 为真时，指针下方会有一团跟随的高光（像玻璃在反光）。
/// 关闭毛玻璃（设置里）时退化为不透明面板，层次和描边保持一致。
class LiquidGlass extends StatefulWidget {
  const LiquidGlass({
    super.key,
    required this.child,
    this.radius = Radii.panel,
    this.padding,
    this.tint,
    this.blur = 26,
    this.enabled = true,
    this.interactive = false,
    this.shadow = true,
    this.elevation = 1.0,
    this.rim = true,
    this.wallpaperOnly = false,
  });

  final Widget child;
  final double radius;

  /// 这块玻璃后面只有窗口壁纸（侧栏、并排的协作面板），没有会滚动的内容。
  /// 壁纸本身就是柔和的渐变，模糊它几乎看不出区别：触屏设备上省掉这次大面积模糊
  /// （Impeller 每帧都要重新模糊），保留半透明底色、高光边和投影，观感不变。
  final bool wallpaperOnly;
  final EdgeInsetsGeometry? padding;

  /// 覆盖玻璃底色，例如选中态的强调色玻璃。
  final Color? tint;
  final double blur;
  final bool enabled;
  final bool interactive;
  final bool shadow;

  /// 投影强度：浮层（提醒、弹窗）用更高的值。
  final double elevation;
  final bool rim;

  @override
  State<LiquidGlass> createState() => _LiquidGlassState();
}

class _LiquidGlassState extends State<LiquidGlass> with SingleTickerProviderStateMixin {
  final _pointer = ValueNotifier<Offset?>(null);
  late final AnimationController _hover = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));

  @override
  void dispose() {
    _pointer.dispose();
    _hover.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final glassOn = widget.enabled && VisualPrefs.glassOf(context);
    final useBlur = glassOn && !(widget.wallpaperOnly && touchFirst);
    final br = BorderRadius.circular(widget.radius);
    final fill = widget.tint ?? (glassOn ? c.pane : c.paneSolid);

    Widget content = widget.padding == null ? widget.child : Padding(padding: widget.padding!, child: widget.child);

    // 底色 + 上半部分的柔光，让玻璃有“厚度”。
    Widget body = DecoratedBox(
      decoration: BoxDecoration(color: fill, borderRadius: br),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: br,
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.white.withValues(alpha: c.isDark ? 0.035 : 0.25),
              Colors.white.withValues(alpha: 0),
            ],
            stops: const [0, 0.4],
          ),
        ),
        child: content,
      ),
    );

    if (widget.rim || widget.interactive) {
      body = CustomPaint(
        foregroundPainter: _RimPainter(
          radius: widget.radius,
          rim: c.glassRim,
          dark: c.isDark,
          pointer: _pointer,
          hover: _hover,
          drawRim: widget.rim,
        ),
        child: body,
      );
    }

    final blurScale = VisualPrefs.blurScaleOf(context);
    final effectiveBlur = (widget.blur * blurScale).clamp(0.0, widget.blur);
    if (useBlur && effectiveBlur >= 1.0) {
      body = BackdropFilter(filter: glassFilter(blur: effectiveBlur), child: body);
    }
    body = ClipRRect(borderRadius: br, child: body);

    if (widget.shadow) {
      final e = widget.elevation;
      body = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: br,
          boxShadow: [
            BoxShadow(
              color: c.shadow.withValues(alpha: (c.isDark ? 0.45 : 0.5) * e),
              blurRadius: 24 * e,
              spreadRadius: -8,
              offset: Offset(0, 8 * e),
            ),
          ],
        ),
        child: body,
      );
    }

    final interactive = widget.interactive && !VisualPrefs.reduced(context);
    if (!interactive && _hover.value != 0) {
      _hover.value = 0;
      _pointer.value = null;
    }
    if (interactive) {
      body = MouseRegion(
        onEnter: (_) => _hover.forward(),
        onExit: (_) => _hover.reverse(),
        onHover: (e) => _pointer.value = e.localPosition,
        child: body,
      );
    }
    return body;
  }
}

class _RimPainter extends CustomPainter {
  _RimPainter({
    required this.radius,
    required this.rim,
    required this.dark,
    required this.pointer,
    required this.hover,
    required this.drawRim,
  }) : super(repaint: Listenable.merge([pointer, hover]));

  final double radius;
  final Color rim;
  final bool dark;
  final ValueListenable<Offset?> pointer;
  final Animation<double> hover;
  final bool drawRim;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect.deflate(0.5), Radius.circular(radius));

    // 指针高光：一团柔和的反光跟着鼠标走。
    final p = pointer.value;
    final h = hover.value;
    if (p != null && h > 0) {
      canvas.save();
      canvas.clipRRect(rrect);
      final r = (size.shortestSide * 0.9).clamp(60.0, 220.0);
      canvas.drawCircle(
        p,
        r,
        Paint()
          ..shader = ui.Gradient.radial(p, r, [
            Colors.white.withValues(alpha: (dark ? 0.09 : 0.35) * h),
            Colors.white.withValues(alpha: 0),
          ]),
      );
      canvas.restore();
    }

    if (!drawRim) return;
    // 镜面高光边：上沿最亮，两侧淡出，下沿有一点反光。
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          rim,
          rim.withValues(alpha: rim.a * 0.18),
          rim.withValues(alpha: rim.a * 0.08),
          rim.withValues(alpha: rim.a * (dark ? 0.18 : 0.4)),
        ],
        stops: const [0, 0.18, 0.7, 1],
      ).createShader(rect);
    canvas.drawRRect(rrect, rimPaint);
  }

  @override
  bool shouldRepaint(_RimPainter old) => old.radius != radius || old.rim != rim || old.dark != dark || old.drawRim != drawRim;
}

/// 玻璃胶囊按钮（工具栏 / 浮动操作）：悬停时高光跟随，按下时轻微下沉。
class GlassButton extends StatefulWidget {
  const GlassButton({
    super.key,
    required this.child,
    required this.onTap,
    this.tooltip,
    this.height = 34,
    this.padding = const EdgeInsets.symmetric(horizontal: 10),
    this.selected = false,
    this.tint,
  });

  final Widget child;
  final VoidCallback? onTap;
  final String? tooltip;
  final double height;
  final EdgeInsetsGeometry padding;
  final bool selected;
  final Color? tint;

  @override
  State<GlassButton> createState() => _GlassButtonState();
}

class _GlassButtonState extends State<GlassButton> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = widget.onTap != null;
    Widget w = AnimatedScale(
      scale: _down ? 0.94 : 1,
      duration: _down ? const Duration(milliseconds: 80) : const Duration(milliseconds: 300),
      curve: _down ? Curves.easeOut : Motion.spring,
      child: LiquidGlass(
        radius: widget.height / 2,
        interactive: enabled,
        elevation: 0.6,
        tint: widget.tint ?? (widget.selected ? c.selection : null),
        child: SizedBox(
          height: widget.height,
          child: Padding(
            padding: widget.padding,
            child: Center(widthFactor: 1, child: widget.child),
          ),
        ),
      ),
    );
    w = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: enabled ? (_) => setState(() => _down = true) : null,
      onTapUp: enabled ? (_) => setState(() => _down = false) : null,
      onTapCancel: enabled ? () => setState(() => _down = false) : null,
      onTap: widget.onTap,
      child: MouseRegion(cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer, child: w),
    );
    if (widget.tooltip != null) w = Tooltip(message: widget.tooltip!, child: w);
    return w;
  }
}

/// 滚动边缘：内容滚到浮动栏下方时逐渐压暗淡出（只用渐变，不嵌套背景模糊）。
class ScrollEdgeScrim extends StatelessWidget {
  const ScrollEdgeScrim({super.key, required this.height, this.top = true});
  final double height;
  final bool top;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return IgnorePointer(
      child: Container(
        height: height,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: top ? Alignment.topCenter : Alignment.bottomCenter,
            end: top ? Alignment.bottomCenter : Alignment.topCenter,
            colors: [c.bg.withValues(alpha: 0.86), c.bg.withValues(alpha: 0.55), c.bg.withValues(alpha: 0)],
            stops: const [0, 0.45, 1],
          ),
        ),
      ),
    );
  }
}

/// 玻璃元素的入场：弹簧上浮 + 轻微放大，不使用透明度（避免模糊层在淡入时消失）。
class GlassEntrance extends StatefulWidget {
  const GlassEntrance({super.key, required this.child, this.delay = Duration.zero, this.offset = 18});
  final Widget child;
  final Duration delay;
  final double offset;

  @override
  State<GlassEntrance> createState() => _GlassEntranceState();
}

class _GlassEntranceState extends State<GlassEntrance> {
  bool _shown = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.delay, () {
      if (mounted) setState(() => _shown = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (VisualPrefs.reduced(context)) return widget.child;
    return SpringBuilder(
      value: _shown ? 1 : 0,
      spring: AppSprings.bouncy,
      builder: (context, t, child) => Transform.translate(
        offset: Offset(0, widget.offset * (1 - t)),
        child: Transform.scale(scale: 0.965 + 0.035 * t, child: child),
      ),
      child: widget.child,
    );
  }
}
