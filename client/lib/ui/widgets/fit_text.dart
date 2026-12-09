import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// 放不下时不再“悄悄截断”的文字：
///
/// * [FitText]：超出 [maxLines] 时照常显示省略号，但悬停（桌面）或长按（触屏）能看到全文；
/// * [PathText]：文件路径从中间省略，永远保留文件名（`src/…/retry.py`），同样带全文提示。
///
/// 只有真的被截断时才包一层 Tooltip，避免每个标签都弹提示。
class FitText extends StatefulWidget {
  const FitText(
    this.text, {
    super.key,
    this.style,
    this.maxLines = 1,
    this.textAlign,
    this.tooltip,
    this.softWrap,
  });

  final String text;
  final TextStyle? style;
  final int maxLines;
  final TextAlign? textAlign;

  /// 截断时提示的内容；默认是全文。
  final String? tooltip;
  final bool? softWrap;

  @override
  State<FitText> createState() => _FitTextState();
}

/// 排版完成后看文字是否真的被省略，再决定要不要提示全文；不依赖 LayoutBuilder，
/// 放在需要固有尺寸的布局（表格、IntrinsicHeight）里也安全。
class _FitTextState extends State<FitText> {
  final _key = GlobalKey();
  bool _cut = false;

  static RenderParagraph? _paragraph(RenderObject? o) {
    if (o == null) return null;
    if (o is RenderParagraph) return o;
    RenderParagraph? found;
    o.visitChildren((child) => found ??= _paragraph(child));
    return found;
  }

  void _check(Duration _) {
    if (!mounted) return;
    final p = _paragraph(_key.currentContext?.findRenderObject());
    final cut = p != null && p.hasSize && p.didExceedMaxLines;
    if (cut != _cut) setState(() => _cut = cut);
  }

  /// 提示框里最多显示 600 个字，再长的内容请展开原文查看。
  static String _capped(String text) => text.length <= 600 ? text : '${text.substring(0, 600)}…';

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback(_check);
    // 画中画小窗等不在导航器里的界面没有 Overlay，提示框无处显示：只显示文字。
    final canTip = Overlay.maybeOf(context) != null;
    return Tooltip(
      message: _cut && canTip ? _capped(widget.tooltip ?? widget.text) : '',
      waitDuration: const Duration(milliseconds: 350),
      triggerMode: TooltipTriggerMode.longPress,
      child: Text(
        widget.text,
        key: _key,
        style: widget.style,
        maxLines: widget.maxLines,
        softWrap: widget.softWrap,
        overflow: TextOverflow.ellipsis,
        textAlign: widget.textAlign,
      ),
    );
  }
}

/// 从中间省略的路径：先保留开头的目录和完整的文件名，放不下时逐步收缩开头。
/// 自绘排版（不用 LayoutBuilder），放在表格、IntrinsicHeight 等需要固有尺寸的布局里也安全。
class PathText extends StatefulWidget {
  const PathText(this.path, {super.key, this.style, this.tooltip, this.textAlign});

  final String path;
  final TextStyle? style;
  final String? tooltip;
  final TextAlign? textAlign;

  /// 计算能放进 [maxWidth] 的显示文本（纯函数，便于测试）。
  static String fit(String path, TextStyle style, double maxWidth,
      {TextScaler scaler = TextScaler.noScaling, TextDirection direction = TextDirection.ltr}) {
    double width(String s) {
      final p = TextPainter(text: TextSpan(text: s, style: style), maxLines: 1, textDirection: direction, textScaler: scaler)
        ..layout();
      final w = p.width;
      p.dispose();
      return w;
    }

    if (path.isEmpty || width(path) <= maxWidth) return path;
    final cut = path.lastIndexOf(RegExp(r'[\\/]'));
    // 尾部：完整文件名（含前面的分隔符）；文件名本身太长时只保留它的结尾。
    final tail = cut >= 0 ? path.substring(cut) : '';
    if (tail.isEmpty || width('…$tail') > maxWidth) {
      var lo = 1, hi = path.length;
      while (lo < hi) {
        final mid = (lo + hi + 1) ~/ 2;
        if (width('…${path.substring(path.length - mid)}') <= maxWidth) {
          lo = mid;
        } else {
          hi = mid - 1;
        }
      }
      return '…${path.substring(path.length - lo)}';
    }
    final headSpace = path.length - tail.length;
    var lo = 0, hi = headSpace;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (width('${path.substring(0, mid)}…$tail') <= maxWidth) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return '${path.substring(0, lo)}…$tail';
  }

  @override
  State<PathText> createState() => _PathTextState();
}

class _PathTextState extends State<PathText> {
  final _key = GlobalKey();
  bool _cut = false;

  void _check(Duration _) {
    if (!mounted) return;
    final r = _key.currentContext?.findRenderObject();
    final cut = r is _RenderPathText && r.shortened;
    if (cut != _cut) setState(() => _cut = cut);
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback(_check);
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final canTip = Overlay.maybeOf(context) != null;
    return Tooltip(
      message: _cut && canTip ? (widget.tooltip ?? widget.path) : '',
      waitDuration: const Duration(milliseconds: 350),
      triggerMode: TooltipTriggerMode.longPress,
      child: _PathTextBox(
        key: _key,
        path: widget.path,
        style: style,
        scaler: MediaQuery.textScalerOf(context),
        direction: Directionality.of(context),
        align: widget.textAlign ?? TextAlign.start,
      ),
    );
  }
}

class _PathTextBox extends LeafRenderObjectWidget {
  const _PathTextBox({super.key, required this.path, required this.style, required this.scaler, required this.direction, required this.align});
  final String path;
  final TextStyle style;
  final TextScaler scaler;
  final TextDirection direction;
  final TextAlign align;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderPathText(path, style, scaler, direction, align);

  @override
  void updateRenderObject(BuildContext context, _RenderPathText r) => r
    ..path = path
    ..style = style
    ..scaler = scaler
    ..direction = direction
    ..align = align;
}

class _RenderPathText extends RenderBox {
  _RenderPathText(this._path, this._style, this._scaler, this._direction, this._align);

  String _path;
  TextStyle _style;
  TextScaler _scaler;
  TextDirection _direction;
  TextAlign _align;
  final _painter = TextPainter(maxLines: 1);
  String _shown = '';

  bool get shortened => _shown != _path;

  set path(String v) {
    if (v == _path) return;
    _path = v;
    markNeedsLayout();
    markNeedsSemanticsUpdate();
  }

  set style(TextStyle v) {
    if (v == _style) return;
    _style = v;
    markNeedsLayout();
  }

  set scaler(TextScaler v) {
    if (v == _scaler) return;
    _scaler = v;
    markNeedsLayout();
  }

  set direction(TextDirection v) {
    if (v == _direction) return;
    _direction = v;
    markNeedsLayout();
  }

  set align(TextAlign v) {
    if (v == _align) return;
    _align = v;
    markNeedsPaint();
  }

  double _measure(String text) {
    _painter
      ..text = TextSpan(text: text, style: _style)
      ..textDirection = _direction
      ..textScaler = _scaler
      ..layout();
    return _painter.width;
  }

  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) => _measure(_path);

  @override
  double computeMinIntrinsicHeight(double width) {
    _measure(_path);
    return _painter.height;
  }

  @override
  double computeMaxIntrinsicHeight(double width) => computeMinIntrinsicHeight(width);

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final full = _measure(_path);
    return constraints.constrain(Size(full, _painter.height));
  }

  @override
  void performLayout() {
    final full = _measure(_path);
    final width = constraints.hasBoundedWidth ? constraints.maxWidth : full;
    _shown = full <= width ? _path : PathText.fit(_path, _style, width, scaler: _scaler, direction: _direction);
    _measure(_shown);
    size = constraints.constrain(Size(_painter.width, _painter.height));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final dx = switch (_align) {
      TextAlign.end || TextAlign.right => size.width - _painter.width,
      TextAlign.center => (size.width - _painter.width) / 2,
      _ => 0.0,
    };
    context.canvas.save();
    context.canvas.clipRect(offset & size);
    _painter.paint(context.canvas, offset + Offset(dx, 0));
    context.canvas.restore();
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..isSemanticBoundary = true
      ..label = _path
      ..textDirection = _direction;
  }

  @override
  void dispose() {
    _painter.dispose();
    super.dispose();
  }
}
