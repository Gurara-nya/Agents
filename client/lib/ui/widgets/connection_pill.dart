import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../state/app_controller.dart';
import 'common.dart';

/// 连接状态：呼吸光点 + 主机名 + 实时延迟。
class ConnectionPill extends StatelessWidget {
  const ConnectionPill({super.key, this.onTap, this.compact = false});
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Pressable(
      onTap: onTap,
      tooltip: app.isDemo ? '演示模式：数据来自本地模拟' : '已连接 ${app.host?.name ?? '主机'}',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(4, 3, 10, 3),
        decoration: BoxDecoration(
          color: hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.035)),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: c.paneBorder),
        ),
        child: ValueListenableBuilder<int?>(
          valueListenable: app.latency,
          builder: (context, ms, _) {
            final color = ms == null ? c.warning : (ms < 80 ? c.success : c.warning);
            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PulseDot(color: color, size: 7),
                if (!compact) ...[
                  Text(
                    app.isDemo ? '演示' : (app.remote?.base.host == '127.0.0.1' || app.remote?.base.host == 'localhost' ? '本机' : '主机'),
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: c.textSecondary),
                  ),
                  const SizedBox(width: 6),
                ],
                if (ms != null)
                  AnimatedNumber(
                    ms,
                    suffix: ' ms',
                    style: monoStyle(context, size: 11, color: c.textTertiary),
                  )
                else
                  Text('重连中', style: TextStyle(fontSize: 11, color: c.warning)),
              ],
            );
          },
        ),
      ),
    );
  }
}
