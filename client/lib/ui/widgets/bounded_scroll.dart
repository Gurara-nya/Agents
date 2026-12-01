import 'package:material_ui/material_ui.dart';

import '../../core/platform.dart';
import 'clamped.dart';

/// 页面里有最大高度的一块内容（终端输出、文件差异）。
///
/// * 鼠标 / 触控板（桌面）：区域内独立滚动；滚到头以后，滚轮自动交给外层页面；
/// * 触屏（手机、平板、折叠屏）：不再在页面里嵌一个能上下拖的小窗口——手指落在上面时整页会“滚不动”。
///   改为预览：超出的部分折叠并淡出，点「展开全部」后整块内容随页面一起滚动。
///
/// [tail] 为真时预览末尾（终端输出看最新的几行），否则预览开头（差异从第一处改动看起）。
class BoundedScrollArea extends StatelessWidget {
  const BoundedScrollArea({
    super.key,
    required this.maxHeight,
    required this.child,
    this.tail = false,
    this.padding = EdgeInsets.zero,
  });

  final double maxHeight;
  final Widget child;
  final bool tail;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (touchFirst) {
      return Padding(
        padding: padding,
        child: ClampedContent(
          maxHeight: maxHeight,
          tail: tail,
          expandLabel: '展开全部',
          child: child,
        ),
      );
    }
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: SingleChildScrollView(reverse: tail, padding: padding, child: child),
    );
  }
}
