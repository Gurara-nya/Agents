import 'dart:math' as math;
import 'dart:ui' show DisplayFeatureState, DisplayFeatureType;

import 'package:flutter/widgets.dart';

/// 折叠屏的折痕 / 铰链（窗口坐标，逻辑像素）。
///
/// 安卓通过 Jetpack WindowManager 报告折叠状态：完全展开（flat）时内容可以跨过折痕；
/// 半开（书本 / 桌面形态）或有物理铰链时，内容不要压在折痕上，界面按折痕分成两半。
@immutable
class FoldInfo {
  const FoldInfo({required this.bounds, required this.vertical, required this.separating, required this.halfOpened});

  final Rect bounds;

  /// 竖向折痕（左右两半，书本形态）；否则是横向折痕（上下两半，桌面形态）。
  final bool vertical;

  /// 内容应当避开折痕：有物理铰链，或者设备半开。
  final bool separating;
  final bool halfOpened;

  static FoldInfo? of(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    for (final f in MediaQuery.displayFeaturesOf(context)) {
      if (f.type != DisplayFeatureType.fold && f.type != DisplayFeatureType.hinge) continue;
      final b = f.bounds;
      // 折痕贯穿整个窗口才算（分屏 / 自由窗口里只露出一部分时按普通窗口处理）。
      final vertical = b.height >= size.height - 1 && b.width < size.width / 3;
      final horizontal = b.width >= size.width - 1 && b.height < size.height / 3;
      if (!vertical && !horizontal) continue;
      final halfOpened = f.state == DisplayFeatureState.postureHalfOpened;
      return FoldInfo(
        bounds: b,
        vertical: vertical,
        separating: f.type == DisplayFeatureType.hinge || halfOpened || b.shortestSide > 0,
        halfOpened: halfOpened,
      );
    }
    return null;
  }
}

/// 浮动玻璃面板与窗口边缘（以及系统栏）之间的留白。
///
/// 桌面上四周留 10；安卓 / 平板上先让出状态栏（通知栏）、导航条 / 任务栏（Dock）和刘海，再留一点呼吸空间。
/// 壁纸照常铺满整个屏幕（包括系统栏后面），只有面板内容让开。
EdgeInsets floatingInsets(BuildContext context, {double gap = 10, double barGap = 4}) {
  final safe = MediaQuery.paddingOf(context);
  double side(double inset) => inset > 0 ? inset + barGap : gap;
  return EdgeInsets.fromLTRB(
    math.max(side(safe.left), gap),
    side(safe.top),
    math.max(side(safe.right), gap),
    side(safe.bottom),
  );
}
