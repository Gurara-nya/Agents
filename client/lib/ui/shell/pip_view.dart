import 'package:material_ui/material_ui.dart';

import '../../core/system_bridge.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../widgets/member_avatar.dart';
import '../widgets/orbit_logo.dart';
import '../widgets/fit_text.dart';
import '../widgets/token_count.dart';

/// 画中画（悬浮窗）时只显示这张小卡片；平时原样显示应用。
///
/// 进入悬浮窗时，原来的界面保持在进入前的尺寸上（不在小窗尺寸里重新排版、不绘制、动画暂停），
/// 回到全屏时立刻恢复，滚动位置和输入内容都在。卡片放在导航之上，打开着的弹层不会盖住它。
class PipSwitch extends StatelessWidget {
  const PipSwitch({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: SystemBridge.instance.pipMode,
      builder: (context, pip, _) => Stack(
        fit: StackFit.expand,
        children: [
          _Frozen(frozen: pip, child: child),
          if (pip) const Positioned.fill(child: PipStatusView()),
        ],
      ),
    );
  }
}

class _Frozen extends StatefulWidget {
  const _Frozen({required this.frozen, required this.child});
  final bool frozen;
  final Widget child;

  @override
  State<_Frozen> createState() => _FrozenState();
}

class _FrozenState extends State<_Frozen> {
  Size? _last;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, cons) {
        if (!widget.frozen) _last = cons.biggest;
        final size = widget.frozen ? (_last ?? cons.biggest) : cons.biggest;
        return TickerMode(
          enabled: !widget.frozen,
          child: Offstage(
            offstage: widget.frozen,
            child: OverflowBox(
              alignment: Alignment.topLeft,
              minWidth: size.width,
              maxWidth: size.width,
              minHeight: size.height,
              maxHeight: size.height,
              child: widget.child,
            ),
          ),
        );
      },
    );
  }
}

/// 悬浮窗里的进度卡片：谁在工作、在做什么、有几项需要你处理。按 4:3 设计，随小窗大小整体缩放。
class PipStatusView extends StatelessWidget {
  const PipStatusView({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [c.bg, c.bgDeep]),
      ),
      child: FittedBox(
        child: SizedBox(
          width: 320,
          height: 240,
          child: ListenableBuilder(
            listenable: Listenable.merge([app.presenceTick, app.pendingApprovals, app.pendingQuestions]),
            builder: (context, _) {
              final busy = [
                for (final n in app.members)
                  if (n.value.status.isActive) n.value,
              ];
              final pending = app.pendingApprovals.value.length + app.pendingQuestions.value.length;
              return Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const OrbitLogo(size: 24),
                        const SizedBox(width: 8),
                        Text('Agents', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.text)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FitText(app.room?.name ?? '', style: TextStyle(fontSize: 13, color: c.textSecondary), textAlign: TextAlign.end),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Expanded(
                      child: busy.isEmpty
                          ? Row(
                              children: [
                                Icon(Icons.check_circle_rounded, size: 22, color: c.success),
                                const SizedBox(width: 10),
                                Text('成员都忙完了', style: TextStyle(fontSize: 15, color: c.text)),
                              ],
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final m in busy.take(3))
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 9),
                                    child: Row(
                                      children: [
                                        MemberAvatar(memberId: m.id, size: 30, status: m.status),
                                        const SizedBox(width: 10),
                                        Text(m.name, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.text)),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: FitText((m.activity?.trim().isNotEmpty ?? false) ? m.activity!.trim() : m.status.label, style: TextStyle(fontSize: 13, color: c.textSecondary)),
                                        ),
                                      ],
                                    ),
                                  ),
                                if (busy.length > 3)
                                  Text('还有 ${busy.length - 3} 位在工作', style: TextStyle(fontSize: 12, color: c.textTertiary)),
                              ],
                            ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: (pending > 0 ? c.warning : c.accent).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            pending > 0 ? Icons.notifications_active_rounded : Icons.open_in_full_rounded,
                            size: 16,
                            color: pending > 0 ? c.warning : c.accent,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: FitText(
                              pending > 0 ? '$pending 项需要你处理' : '点小窗回到应用',
                              style: TextStyle(fontSize: 13, color: pending > 0 ? c.warning : c.textSecondary),
                            ),
                          ),
                          if (app.capabilities.roomTokenUsage)
                            TokenCount(
                              value: app.roomTokens,
                              style: TextStyle(fontSize: 13, color: c.accent),
                              reduceMotion: app.settings.reduceMotion,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
