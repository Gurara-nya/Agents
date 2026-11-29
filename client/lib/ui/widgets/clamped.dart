import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'common.dart';
import 'size_reporter.dart';

/// 长内容折叠：超过 [maxHeight] 时只露出开头并淡出，底部给“展开全文”。
/// 首次测量时直接定格，不播放收起动画；之后展开 / 收起用弹簧过渡。
class ClampedContent extends StatefulWidget {
  const ClampedContent({super.key, required this.child, this.maxHeight = 340, this.enabled = true});

  final Widget child;
  final double maxHeight;

  /// 流式输出中、或刚刚实时收到的消息不折叠。
  final bool enabled;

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
    final factor = !over || _open ? 1.0 : widget.maxHeight / _full!;
    Widget body = ClipRect(
      child: SpringBuilder(
        key: ValueKey(_generation),
        value: factor,
        spring: AppSprings.smooth,
        builder: (context, f, child) => Align(
          alignment: Alignment.topLeft,
          heightFactor: f.clamp(0.0, 1.0),
          child: child,
        ),
        child: SizeReporter(onSize: _measured, child: widget.child),
      ),
    );
    if (over && !_open) {
      body = ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black, Colors.black, Colors.transparent],
          stops: [0, 0.7, 1],
        ).createShader(rect),
        child: body,
      );
    }
    if (!over) return body;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        body,
        Pressable(
          onTap: () => setState(() => _open = !_open),
          builder: (context, hi, _) => Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _open ? '收起' : '展开全文',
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
