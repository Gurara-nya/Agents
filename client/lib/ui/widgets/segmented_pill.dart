import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'common.dart';

/// 分段选择器：选中块在分段间滑动。用于发言方式、右栏页签、主题等。
class SegmentedPill<T> extends StatelessWidget {
  const SegmentedPill({
    super.key,
    required this.values,
    required this.selected,
    required this.label,
    required this.onChanged,
    this.badge,
    this.icon,
    this.height = 34,
    this.accent,
  });

  final List<T> values;
  final T selected;
  final String Function(T value) label;
  final ValueChanged<T> onChanged;
  final int Function(T value)? badge;
  final IconData? Function(T value)? icon;
  final double height;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final n = values.length;
    final index = values.indexOf(selected).clamp(0, n - 1);
    final ax = n == 1 ? 0.0 : -1 + 2 * index / (n - 1);
    final inner = height - 6;
    return Container(
      height: height,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.045) : Colors.black.withValues(alpha: 0.045),
        borderRadius: BorderRadius.circular(height / 2),
        border: Border.all(color: c.paneBorder),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          AnimatedAlign(
            alignment: Alignment(ax, 0),
            duration: Motion.medium,
            curve: Motion.emphasized,
            child: FractionallySizedBox(
              widthFactor: 1 / n,
              heightFactor: 1,
              child: AnimatedContainer(
                duration: Motion.medium,
                decoration: BoxDecoration(
                  color: c.isDark ? Colors.white.withValues(alpha: 0.11) : Colors.white,
                  borderRadius: BorderRadius.circular(inner / 2),
                  border: Border.all(color: (accent ?? c.paneBorder).withValues(alpha: accent == null ? 1 : 0.5)),
                  boxShadow: [
                    BoxShadow(
                      color: (accent ?? Colors.black).withValues(alpha: accent == null ? (c.isDark ? 0.3 : 0.08) : 0.25),
                      blurRadius: 10,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (final v in values)
                Expanded(
                  child: Pressable(
                    onTap: () => onChanged(v),
                    pressScale: 0.94,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (icon?.call(v) != null) ...[
                              Icon(icon!(v), size: 14, color: v == selected ? c.text : c.textTertiary),
                              const SizedBox(width: 5),
                            ],
                            Flexible(
                              child: AnimatedDefaultTextStyle(
                                duration: Motion.fast,
                                style: TextStyle(
                                  fontFamily: AppFonts.family,
                                  fontFamilyFallback: AppFonts.fallback,
                                  fontSize: 12.5,
                                  fontWeight: v == selected ? FontWeight.w600 : FontWeight.w500,
                                  color: v == selected ? c.text : c.textSecondary,
                                ),
                                child: Text(label(v), maxLines: 1, overflow: TextOverflow.fade, softWrap: false),
                              ),
                            ),
                            if ((badge?.call(v) ?? 0) > 0) ...[
                              const SizedBox(width: 5),
                              CountBadge(badge!(v), small: true, color: c.warning),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
