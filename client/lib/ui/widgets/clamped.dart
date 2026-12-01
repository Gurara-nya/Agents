import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'common.dart';
import 'size_reporter.dart';

/// 长内容折叠：超过 [maxHeight] 时只露出一部分并淡出，旁边给“展开全文”。
///
/// * 首次测量时直接定格，不播放收起动画；之后展开 / 收起用弹簧过渡；
/// * 内容还在增长（流式输出、终端日志）时，折叠高度保持不变，不会一跳一跳；
/// * [tail] 为真时露出的是末尾（终端输出看最新几行），淡出在上沿；
/// * 组件结构始终不变：展开、收起、内容长短变化都不会让里面的内容重建（状态、选区都保留）。
class ClampedContent extends StatefulWidget {
  const ClampedContent({
    super.key,
    required this.child,
    this.maxHeight = 340,
    this.enabled = true,
    this.tail = false,
    this.expandLabel = '展开全文',
  });

  final Widget child;
  final double maxHeight;

  /// 流式输出中、或刚刚实时收到的消息不折叠。
  final bool enabled;
  final bool tail;
  final String expandLabel;

  @override
  State<ClampedContent> createState() => _ClampedContentState();
}

class _ClampedContentState extends State<ClampedContent> {
  double? _full;
  bool _open = false;
  int _generation = 0;

  bool get _over => widget.enabled && _full != null && _full! > widget.maxHeight + 60;

  void _measured(Size size) {
    if (!mounted || _full == size.height) return;
    final first = _full == null;
    setState(() {
      _full = size.height;
      if (first) _generation++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final over = _over;
    final full = _full;
    // 弹簧驱动“露出的高度”而不是比例：内容变长时折叠高度保持不变，只有展开 / 收起才有动画。
    final target = full == null ? 0.0 : (!over || _open ? full : widget.maxHeight);
    final body = _FadeMask(
      enabled: over && !_open,
      tail: widget.tail,
      child: ClipRect(
        child: SpringBuilder(
          key: ValueKey(_generation),
          value: target,
          spring: AppSprings.smooth,
          builder: (context, h, child) {
            final f = (!over || full == null || full <= 0) ? 1.0 : (h / full).clamp(0.0, 1.0);
            return Align(
              alignment: widget.tail ? Alignment.bottomLeft : Alignment.topLeft,
              heightFactor: f,
              child: child,
            );
          },
          child: SizeReporter(onSize: _measured, child: widget.child),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        body,
        if (over)
          Pressable(
            onTap: () => setState(() => _open = !_open),
            builder: (context, hi, _) => Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _open ? '收起' : widget.expandLabel,
                    style: TextStyle(fontSize: 12.5, color: hi ? c.text : c.accent, fontWeight: FontWeight.w500),
                  ),
                  Icon(
                    _open ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                    size: 16,
                    color: hi ? c.text : c.accent,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// 只在需要时才淡出的遮罩：不淡出时直接绘制子节点，不额外开离屏图层（长列表里每一项都省一次合成）。
class _FadeMask extends SingleChildRenderObjectWidget {
  const _FadeMask({required this.enabled, required this.tail, super.child});

  final bool enabled;
  final bool tail;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderFadeMask(enabled, tail);

  @override
  void updateRenderObject(BuildContext context, _RenderFadeMask renderObject) {
    renderObject
      ..enabled = enabled
      ..tail = tail;
  }
}

class _RenderFadeMask extends RenderProxyBox {
  _RenderFadeMask(this._enabled, this._tail);

  bool _enabled;
  bool _tail;

  set enabled(bool value) {
    if (value == _enabled) return;
    _enabled = value;
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  set tail(bool value) {
    if (value == _tail) return;
    _tail = value;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => _enabled && child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    if (!_enabled) {
      layer = null;
      context.paintChild(child, offset);
      return;
    }
    final shader = LinearGradient(
      begin: _tail ? Alignment.bottomCenter : Alignment.topCenter,
      end: _tail ? Alignment.topCenter : Alignment.bottomCenter,
      colors: const [Colors.black, Colors.black, Colors.transparent],
      stops: const [0, 0.7, 1],
    ).createShader(Offset.zero & size);
    final mask = (layer as ShaderMaskLayer?) ?? ShaderMaskLayer();
    mask
      ..shader = shader
      ..maskRect = offset & size
      ..blendMode = BlendMode.dstIn;
    layer = mask;
    context.pushLayer(mask, (context, offset) => context.paintChild(child, offset), offset);
  }
}
