import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'common.dart';

/// 液态分段选择器：滑块两侧各有一根弹簧，移动时被拉长、到位后收拢。
/// 用于发言方式、会议桌页签、主题等。
class SegmentedPill<T> extends StatefulWidget {
  const SegmentedPill({
    super.key,
    required this.values,
    required this.selected,
    required this.label,
    required this.onChanged,
    this.badge,
    this.icon,
    this.height = 32,
    this.accent,
  });

  final List<T> values;
  final T selected;
  final String Function(T value) label;
  final ValueChanged<T> onChanged;
  final int Function(T value)? badge;
  final IconData? Function(T value)? icon;
  final double height;

  /// 选中块着色（默认是中性的玻璃白）。
  final Color? accent;

  @override
  State<SegmentedPill<T>> createState() => _SegmentedPillState<T>();
}

class _SegmentedPillState<T> extends State<SegmentedPill<T>> with TickerProviderStateMixin {
  // 以“分段”为单位记录滑块两侧位置（0…n），窗口缩放时无需重新定位。
  late int _index = _selectedIndex;
  late final LiquidSpan _span = LiquidSpan(this, start: _index.toDouble(), end: _index + 1.0);

  int get _selectedIndex => widget.values.indexOf(widget.selected).clamp(0, widget.values.length - 1);

  @override
  void didUpdateWidget(SegmentedPill<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final i = _selectedIndex;
    if (i != _index) {
      _index = i;
      _span.moveTo(i.toDouble(), i + 1.0, animate: !VisualPrefs.reduced(context));
    }
  }

  @override
  void dispose() {
    _span.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final n = widget.values.length;
    final pad = 3.0;
    return Container(
      height: widget.height,
      padding: EdgeInsets.all(pad),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.black.withValues(alpha: 0.22) : Colors.black.withValues(alpha: 0.055),
        borderRadius: BorderRadius.circular(widget.height / 2),
        border: Border.all(color: c.isDark ? Colors.white.withValues(alpha: 0.06) : Colors.black.withValues(alpha: 0.04)),
      ),
      child: LayoutBuilder(
        builder: (context, cons) {
          final width = cons.maxWidth;
          final seg = width / n;
          final inner = widget.height - pad * 2;
          return Stack(
            fit: StackFit.expand,
            children: [
              AnimatedBuilder(
                animation: _span.listenable,
                builder: (context, _) {
                  final left = _span.start * seg;
                  final right = _span.end * seg;
                  // 拉伸时略微变扁，像液体被拖动。
                  final stretch = (_span.end - _span.start - 1).clamp(0.0, 0.6);
                  final h = inner * (1 - stretch * 0.12);
                  return Positioned(
                    left: left,
                    width: (right - left).clamp(0.0, width),
                    top: (inner - h) / 2,
                    height: h,
                    child: _Thumb(radius: h / 2, accent: widget.accent),
                  );
                },
              ),
              Row(
                children: [
                  for (var i = 0; i < n; i++)
                    Expanded(
                      child: Pressable(
                        onTap: () => widget.onChanged(widget.values[i]),
                        pressScale: 0.94,
                        child: _Label(
                          text: widget.label(widget.values[i]),
                          icon: widget.icon?.call(widget.values[i]),
                          badge: widget.badge?.call(widget.values[i]) ?? 0,
                          selected: i == _selectedIndex,
                          accent: widget.accent,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb({required this.radius, this.accent});
  final double radius;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final base = accent ?? (c.isDark ? const Color(0xFF5A5E68) : Colors.white);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: accent != null
              ? [Color.lerp(base, Colors.white, 0.12)!, base]
              : c.isDark
                  ? [const Color(0xFF6A6E78), const Color(0xFF555963)]
                  : [Colors.white, const Color(0xFFF7F7F9)],
        ),
        border: Border.all(color: Colors.white.withValues(alpha: c.isDark ? 0.14 : 0.9), width: 0.8),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: c.isDark ? 0.35 : 0.12), blurRadius: 6, offset: const Offset(0, 1.5)),
        ],
      ),
    );
  }
}

class _Label extends StatelessWidget {
  const _Label({required this.text, required this.icon, required this.badge, required this.selected, this.accent});
  final String text;
  final IconData? icon;
  final int badge;
  final bool selected;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = selected ? (accent != null ? Colors.white : c.text) : c.textSecondary;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: AnimatedDefaultTextStyle(
                duration: Motion.fast,
                style: TextStyle(
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w500 : FontWeight.w500,
                  color: fg,
                ),
                child: Text(text, maxLines: 1, overflow: TextOverflow.fade, softWrap: false),
              ),
            ),
            if (badge > 0) ...[
              const SizedBox(width: 5),
              CountBadge(badge, small: true, color: c.warning),
            ],
          ],
        ),
      ),
    );
  }
}
