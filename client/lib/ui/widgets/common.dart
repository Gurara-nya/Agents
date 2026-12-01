import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/decor_ticker.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import 'glass.dart';

/// 可点击区域：悬停 / 键盘焦点高亮、按下回弹，Enter / 空格可触发。
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.child,
    this.builder,
    this.pressScale = 0.97,
    this.cursor,
    this.tooltip,
    this.enabled = true,
  }) : assert(child != null || builder != null);

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onSecondaryTap;
  final Widget? child;
  final Widget Function(BuildContext context, bool highlighted, bool pressed)? builder;
  final double pressScale;
  final MouseCursor? cursor;
  final String? tooltip;
  final bool enabled;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _hover = false;
  bool _focus = false;
  bool _down = false;

  bool get _enabled => widget.enabled && (widget.onTap != null || widget.onLongPress != null);

  void _setDown(bool v) {
    if (_down != v && mounted) setState(() => _down = v);
  }

  @override
  Widget build(BuildContext context) {
    final content = widget.builder?.call(context, _enabled && (_hover || _focus), _down) ?? widget.child!;
    Widget w = AnimatedScale(
      scale: _down && _enabled ? widget.pressScale : 1,
      duration: _down ? const Duration(milliseconds: 90) : const Duration(milliseconds: 260),
      curve: _down ? Curves.easeOut : Motion.spring,
      child: content,
    );
    w = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: _enabled ? (_) => _setDown(true) : null,
      onTapUp: _enabled ? (_) => _setDown(false) : null,
      onTapCancel: _enabled ? () => _setDown(false) : null,
      onTap: _enabled ? widget.onTap : null,
      onLongPress: _enabled ? widget.onLongPress : null,
      onSecondaryTap: widget.onSecondaryTap,
      child: w,
    );
    w = FocusableActionDetector(
      enabled: _enabled,
      mouseCursor: _enabled ? (widget.cursor ?? SystemMouseCursors.click) : MouseCursor.defer,
      onShowHoverHighlight: (v) => setState(() => _hover = v),
      onShowFocusHighlight: (v) => setState(() => _focus = v),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
          widget.onTap?.call();
          return null;
        }),
      },
      child: w,
    );
    if (widget.tooltip != null) {
      w = Semantics(
        button: _enabled,
        enabled: _enabled,
        label: widget.tooltip,
        child: Tooltip(message: widget.tooltip!, child: w),
      );
    }
    return w;
  }
}

/// 半透明面板。开启毛玻璃时对背后的流场做模糊。
class GlassPanel extends StatelessWidget {
  const GlassPanel({
    super.key,
    required this.child,
    this.radius = Radii.panel,
    this.padding,
    this.blur = true,
    this.color,
    this.shadow = true,
    this.elevation = 1.0,
    this.wallpaperOnly = false,
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry? padding;
  final bool blur;

  /// 见 [LiquidGlass.wallpaperOnly]。
  final bool wallpaperOnly;
  final Color? color;
  final bool shadow;
  final double elevation;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: LiquidGlass(
          radius: radius,
          padding: padding,
          enabled: blur,
          tint: color,
          shadow: shadow,
          elevation: elevation,
          wallpaperOnly: wallpaperOnly,
          child: child,
        ),
      );
}

/// 数字角标；数字变化时弹一下。
class CountBadge extends StatelessWidget {
  const CountBadge(this.count, {super.key, this.color, this.small = false});
  final int count;
  final Color? color;
  final bool small;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final bg = color ?? c.danger;
    return AnimatedSwitcher(
      duration: Motion.medium,
      switchInCurve: Motion.spring,
      switchOutCurve: Curves.easeIn,
      transitionBuilder: (child, a) => ScaleTransition(scale: a, child: FadeTransition(opacity: a, child: child)),
      child: count <= 0
          ? const SizedBox.shrink(key: ValueKey('empty'))
          : Container(
              key: ValueKey(count),
              constraints: BoxConstraints(minWidth: small ? 16 : 18, minHeight: small ? 16 : 18),
              padding: EdgeInsets.symmetric(horizontal: small ? 4 : 5),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(9),
                boxShadow: [BoxShadow(color: bg.withValues(alpha: 0.45), blurRadius: 8)],
              ),
              child: Text(
                count > 99 ? '99+' : '$count',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: small ? 10 : 10.5,
                  fontWeight: FontWeight.w600,
                  height: 1.1,
                ),
              ),
            ),
    );
  }
}

/// 小标签。
class Tag extends StatelessWidget {
  const Tag(this.text, {super.key, this.color, this.icon, this.filled = false, this.mono = false});
  final String text;
  final Color? color;
  final IconData? icon;
  final bool filled;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = color ?? c.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: filled ? fg.withValues(alpha: 0.14) : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: fg.withValues(alpha: filled ? 0.0 : 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[Icon(icon, size: 11.5, color: fg), const SizedBox(width: 4)],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? monoStyle(context, size: 11, color: fg, weight: FontWeight.w500)
                  : TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: fg, height: 1.3),
            ),
          ),
        ],
      ),
    );
  }
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key, this.trailing});
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 2, 8),
      child: Row(
        children: [
          Text(text.toUpperCase(), style: context.textStyles.labelSmall),
          const Spacer(),
          ?trailing,
        ],
      ),
    );
  }
}

/// 图标按钮：悬停时出现柔和底色。
class IconAction extends StatelessWidget {
  const IconAction({
    super.key,
    required this.icon,
    this.onTap,
    this.tooltip,
    this.size = 32,
    this.iconSize = 18,
    this.color,
    this.active = false,
    this.badge = 0,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final double size;
  final double iconSize;
  final Color? color;
  final bool active;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: tooltip,
      pressScale: 0.9,
      builder: (context, hi, pressed) => Stack(
        clipBehavior: Clip.none,
        children: [
          AnimatedContainer(
            duration: Motion.fast,
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: active ? c.accentSoft : (hi ? c.hover : Colors.transparent),
              borderRadius: BorderRadius.circular(size * 0.32),
            ),
            child: Icon(
              icon,
              size: iconSize,
              color: onTap == null ? c.textTertiary : (active ? c.accent : (color ?? (hi ? c.text : c.textSecondary))),
            ),
          ),
          if (badge > 0) Positioned(right: -3, top: -3, child: CountBadge(badge, small: true, color: c.warning)),
        ],
      ),
    );
  }
}

/// 入场：淡入并从下方滑入，可延迟以做交错。
class FadeSlideIn extends StatefulWidget {
  const FadeSlideIn({
    super.key,
    required this.child,
    this.delay = Duration.zero,
    this.duration = Motion.slow,
    this.offset = const Offset(0, 14),
    this.enabled = true,
  });

  final Widget child;
  final Duration delay;
  final Duration duration;
  final Offset offset;
  final bool enabled;

  @override
  State<FadeSlideIn> createState() => _FadeSlideInState();
}

class _FadeSlideInState extends State<FadeSlideIn> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: widget.duration);
  late final CurvedAnimation _t = CurvedAnimation(parent: _c, curve: Motion.emphasizedDecel);
  Timer? _timer;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (!widget.enabled || VisualPrefs.reduced(context)) {
      _c.value = 1;
    } else if (widget.delay == Duration.zero) {
      _c.forward();
    } else {
      _timer = Timer(widget.delay, () {
        if (mounted) _c.forward();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _t.dispose();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _t,
      child: AnimatedBuilder(
        animation: _t,
        builder: (context, child) => Transform.translate(offset: widget.offset * (1 - _t.value), child: child),
        child: widget.child,
      ),
    );
  }
}

/// 新消息入场：高度从 0 展开，把旧消息平滑地顶上去，同时淡入上浮。
class RiseIn extends StatefulWidget {
  const RiseIn({super.key, required this.child, this.enabled = true});
  final Widget child;
  final bool enabled;

  @override
  State<RiseIn> createState() => _RiseInState();
}

class _RiseInState extends State<RiseIn> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 520));
  late final CurvedAnimation _size = CurvedAnimation(parent: _c, curve: Motion.emphasized);
  late final CurvedAnimation _fade = CurvedAnimation(parent: _c, curve: const Interval(0.15, 1, curve: Curves.easeOut));
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (!widget.enabled || VisualPrefs.reduced(context)) {
      _c.value = 1;
    } else {
      _c.forward();
    }
  }

  @override
  void dispose() {
    _size.dispose();
    _fade.dispose();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizeTransition(
      sizeFactor: _size,
      alignment: Alignment.topLeft,
      child: FadeTransition(
        opacity: _fade,
        child: AnimatedBuilder(
          animation: _fade,
          builder: (context, child) => Transform.translate(offset: Offset(0, 18 * (1 - _fade.value)), child: child),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 三个跳动的点：成员正在思考。
class TypingDots extends StatefulWidget {
  const TypingDots({super.key, required this.color, this.size = 6});
  final Color color;
  final double size;

  @override
  State<TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<TypingDots> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.stop();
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
    final s = widget.size;
    return SizedBox(
      height: s * 2.4,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) SizedBox(width: s * 0.6),
              Builder(builder: (context) {
                final phase = (_c.value - i * 0.16) % 1.0;
                final lift = math.max(0.0, math.sin(phase * math.pi * 2));
                return Transform.translate(
                  offset: Offset(0, -lift * s * 0.6),
                  child: Container(
                    width: s,
                    height: s,
                    decoration: BoxDecoration(
                      color: widget.color.withValues(alpha: 0.45 + 0.55 * lift),
                      shape: BoxShape.circle,
                    ),
                  ),
                );
              }),
            ],
          ],
        ),
      ),
    );
  }
}

/// 流式输出时文字末尾闪烁的光标。
class BlinkingCaret extends StatefulWidget {
  const BlinkingCaret({super.key, required this.color, this.height = 16});
  final Color color;
  final double height;

  @override
  State<BlinkingCaret> createState() => _BlinkingCaretState();
}

class _BlinkingCaretState extends State<BlinkingCaret> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
  late final CurvedAnimation _opacity = CurvedAnimation(parent: _c, curve: Curves.easeInOut);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.value = 1;
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _opacity.dispose();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _opacity,
      child: Container(
        width: 7,
        height: widget.height,
        margin: const EdgeInsets.only(left: 2),
        decoration: BoxDecoration(
          color: widget.color,
          borderRadius: BorderRadius.circular(2),
          boxShadow: [BoxShadow(color: widget.color.withValues(alpha: 0.6), blurRadius: 8)],
        ),
      ),
    );
  }
}

/// 呼吸光点（连接状态等）。
class PulseDot extends StatefulWidget {
  const PulseDot({super.key, required this.color, this.size = 8, this.animate = true});
  final Color color;
  final double size;
  final bool animate;

  @override
  State<PulseDot> createState() => _PulseDotState();
}

class _PulseDotState extends State<PulseDot> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));

  void _sync() {
    if (widget.animate && !VisualPrefs.reduced(context)) {
      if (!_c.isAnimating) _c.repeat();
    } else {
      _c.stop();
      _c.value = 0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(PulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.size;
    return SizedBox(
      width: s * 2.2,
      height: s * 2.2,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final t = Curves.easeOut.transform(_c.value);
          return Stack(
            alignment: Alignment.center,
            children: [
              if (widget.animate)
                Container(
                  width: s * (1 + 1.2 * t),
                  height: s * (1 + 1.2 * t),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: widget.color.withValues(alpha: 0.45 * (1 - t)),
                  ),
                ),
              Container(
                width: s,
                height: s,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color,
                  boxShadow: [BoxShadow(color: widget.color.withValues(alpha: 0.6), blurRadius: 6)],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 渐变文字。
class GradientText extends StatelessWidget {
  const GradientText(this.text, {super.key, required this.style, this.colors = brandGradient});
  final String text;
  final TextStyle? style;
  final List<Color> colors;

  @override
  Widget build(BuildContext context) {
    return ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback: (rect) => LinearGradient(colors: colors).createShader(rect),
      child: Text(text, style: style),
    );
  }
}

/// 数字滚动到新值。
class AnimatedNumber extends StatelessWidget {
  const AnimatedNumber(this.value, {super.key, this.style, this.suffix = ''});
  final int value;
  final TextStyle? style;
  final String suffix;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(end: value.toDouble()),
      duration: Motion.slow,
      curve: Motion.emphasized,
      builder: (context, v, _) => Text('${v.round()}$suffix', style: style),
    );
  }
}

/// 空状态提示。
class EmptyHint extends StatelessWidget {
  const EmptyHint({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 32, color: c.textTertiary),
            const SizedBox(height: 10),
            Text(title, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.textSecondary)),
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                subtitle!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: c.textTertiary, height: 1.45),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
