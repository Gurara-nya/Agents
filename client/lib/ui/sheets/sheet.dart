import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../widgets/common.dart';

/// 自适应弹层：宽屏是居中卡片（缩放淡入），窄屏是底部抽屉。
Future<T?> showAdaptiveSheet<T>(BuildContext context, {required WidgetBuilder builder, double maxWidth = 480}) {
  final compact = MediaQuery.sizeOf(context).width < 720;
  if (compact) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.45),
      // useSafeArea 只让开顶部的状态栏：底部的手势条、三键导航和任务栏（Dock）由这里让开；
      // 软键盘弹出时按键盘高度让开（键盘本身已盖住导航条）。
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(ctx).bottom + MediaQuery.paddingOf(ctx).bottom,
          left: MediaQuery.paddingOf(ctx).left,
          right: MediaQuery.paddingOf(ctx).right,
        ),
        child: _Frame(compact: true, child: builder(ctx)),
      ),
    );
  }
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭',
    barrierColor: Colors.black.withValues(alpha: 0.45),
    transitionDuration: Motion.medium,
    pageBuilder: (ctx, a, b) => SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: MediaQuery.sizeOf(ctx).height * 0.86),
          child: _Frame(compact: false, child: builder(ctx)),
        ),
      ),
    ),
    transitionBuilder: (ctx, anim, sec, child) {
      final curved = CurvedAnimation(parent: anim, curve: Motion.emphasizedDecel, reverseCurve: Curves.easeInCubic);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(scale: Tween(begin: 0.94, end: 1.0).animate(curved), child: child),
      );
    },
  );
}

class _Frame extends StatelessWidget {
  const _Frame({required this.compact, required this.child});
  final bool compact;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: compact ? const EdgeInsets.fromLTRB(8, 0, 8, 8) : const EdgeInsets.all(16),
        child: GlassPanel(
          radius: 24,
          color: c.paneSolid,
          // 底色不透明，背景模糊看不见却照样要算：关掉。
          blur: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (compact)
                Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(top: 8),
                  decoration: BoxDecoration(color: c.textTertiary.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(2)),
                ),
              Flexible(child: child),
            ],
          ),
        ),
      ),
    );
  }
}

/// 弹层里的一行：左标签右内容。
class SheetRow extends StatelessWidget {
  const SheetRow({super.key, required this.label, required this.child, this.icon});
  final String label;
  final Widget child;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          if (icon != null) ...[Icon(icon, size: 16, color: c.textTertiary), const SizedBox(width: 10)],
          // 标签列至少 96px 保持对齐，较长的标签（如「关闭时退至系统托盘」）可放宽到 168px 再换行。
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 96, maxWidth: 168),
            child: Text(label, style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
          ),
          const SizedBox(width: 12),
          Expanded(child: Align(alignment: Alignment.centerRight, child: child)),
        ],
      ),
    );
  }
}
