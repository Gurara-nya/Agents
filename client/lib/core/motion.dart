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

/// 视觉偏好：减弱动效、毛玻璃。由根部根据设置和系统无障碍选项注入。
class VisualPrefs extends InheritedWidget {
  const VisualPrefs({super.key, required this.reduceMotion, required this.glass, required super.child});

  final bool reduceMotion;
  final bool glass;

  static VisualPrefs? _of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<VisualPrefs>();

  /// 是否应减弱动效（应用设置或系统“减少动画”）。
  static bool reduced(BuildContext context) {
    final prefs = _of(context);
    return (prefs?.reduceMotion ?? false) || (MediaQuery.maybeDisableAnimationsOf(context) ?? false);
  }

  static bool glassOf(BuildContext context) => _of(context)?.glass ?? true;

  @override
  bool updateShouldNotify(VisualPrefs oldWidget) =>
      oldWidget.reduceMotion != reduceMotion || oldWidget.glass != glass;
}
