import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

/// 动效令牌。时长和曲线集中在这里，方便整体调节节奏。
abstract final class Motion {
  static const Duration fast = Duration(milliseconds: 160);
  static const Duration medium = Duration(milliseconds: 280);
  static const Duration slow = Duration(milliseconds: 460);
  static const Duration page = Duration(milliseconds: 420);

  /// Material 3 强调曲线：起步快、收尾稳。
  static const Curve emphasized = Cubic(0.2, 0.0, 0.0, 1.0);
  static const Curve emphasizedDecel = Cubic(0.05, 0.7, 0.1, 1.0);
  static const Curve emphasizedAccel = Cubic(0.3, 0.0, 0.8, 0.15);

  /// 轻微回弹，用于弹出、选中等“有生命感”的动作。
  static const Curve spring = Cubic(0.34, 1.36, 0.64, 1.0);
  static const Curve standard = Curves.easeOutCubic;
}

/// 弹簧参数（接近 Apple 的交互弹簧：响应快、略带回弹、无拖尾）。
abstract final class AppSprings {
  /// 选中块、滑块：快速贴合，几乎不回弹。
  static final snappy = SpringDescription.withDampingRatio(mass: 1, stiffness: 620, ratio: 0.86);

  /// 面板展开、卡片移动：顺滑。
  static final smooth = SpringDescription.withDampingRatio(mass: 1, stiffness: 300, ratio: 0.9);

  /// 弹出、提醒：明显但克制的回弹。
  static final bouncy = SpringDescription.withDampingRatio(mass: 1, stiffness: 380, ratio: 0.62);

  /// 液态拉伸时较慢的一侧。
  static final trailing = SpringDescription.withDampingRatio(mass: 1, stiffness: 240, ratio: 0.82);
}

/// 用弹簧把数值平滑地带到 [value]。目标变化时从当前位置和速度继续，不会跳变。
class SpringBuilder extends StatefulWidget {
  const SpringBuilder({
    super.key,
    required this.value,
    required this.builder,
    this.spring,
    this.child,
  });

  final double value;
  final SpringDescription? spring;
  final Widget Function(BuildContext context, double value, Widget? child) builder;
  final Widget? child;

  @override
  State<SpringBuilder> createState() => _SpringBuilderState();
}

class _SpringBuilderState extends State<SpringBuilder> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController.unbounded(vsync: this, value: widget.value);

  @override
  void didUpdateWidget(SpringBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value == widget.value) return;
    if (VisualPrefs.reduced(context)) {
      _c.value = widget.value;
    } else {
      _c.animateWith(SpringSimulation(widget.spring ?? AppSprings.smooth, _c.value, widget.value, _c.velocity));
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (context, child) => widget.builder(context, _c.value, child),
        child: widget.child,
      );
}

/// 液态选中块的两条边：朝运动方向的一侧用快弹簧，另一侧用慢弹簧，
/// 移动过程中选中块会被“拉长”，到位后收拢。
class LiquidSpan {
  LiquidSpan(TickerProvider vsync, {required double start, required double end})
      : startC = AnimationController.unbounded(vsync: vsync, value: start),
        endC = AnimationController.unbounded(vsync: vsync, value: end);

  final AnimationController startC;
  final AnimationController endC;

  Listenable get listenable => Listenable.merge([startC, endC]);
  double get start => startC.value;
  double get end => endC.value;

  void moveTo(double start, double end, {bool animate = true}) {
    if (!animate) {
      startC.value = start;
      endC.value = end;
      return;
    }
    final forward = start > startC.value;
    startC.animateWith(SpringSimulation(forward ? AppSprings.trailing : AppSprings.snappy, startC.value, start, startC.velocity));
    endC.animateWith(SpringSimulation(forward ? AppSprings.snappy : AppSprings.trailing, endC.value, end, endC.velocity));
  }

  void dispose() {
    startC.dispose();
    endC.dispose();
  }
}

/// 视觉偏好：减弱动效、毛玻璃与流式并发模糊降级比例。由根部根据设置和系统无障碍选项注入。
class VisualPrefs extends InheritedWidget {
  const VisualPrefs({
    super.key,
    required this.reduceMotion,
    required this.glass,
    this.blurScale = 1.0,
    required super.child,
  });

  final bool reduceMotion;
  final bool glass;

  /// F2：多成员同时流式输出时按比例降低毛玻璃模糊半径（默认 1.0；降级时如 0.45）。
  final double blurScale;

  static VisualPrefs? _of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<VisualPrefs>();

  /// 是否应减弱动效（应用设置或系统“减少动画”）。
  static bool reduced(BuildContext context) {
    final prefs = _of(context);
    return (prefs?.reduceMotion ?? false) || (MediaQuery.maybeDisableAnimationsOf(context) ?? false);
  }

  static bool glassOf(BuildContext context) => _of(context)?.glass ?? true;

  static double blurScaleOf(BuildContext context) => _of(context)?.blurScale ?? 1.0;

  @override
  bool updateShouldNotify(VisualPrefs oldWidget) =>
      oldWidget.reduceMotion != reduceMotion ||
      oldWidget.glass != glass ||
      oldWidget.blurScale != blurScale;
}
