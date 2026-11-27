import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';

/// 接力状态条：谁拿着接力棒、交接进度，以及暂停 / 继续 / 停止 / 取消当前回合。
class RelayBar extends StatelessWidget {
  const RelayBar({super.key, required this.room, required this.compact});
  final RoomController room;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, cons) => ListenableBuilder(
        listenable: room,
        builder: (context, _) => _build(context, compact || cons.maxWidth < 640),
      ),
    );
  }

  Widget _build(BuildContext context, bool compact) {
    final task = room.task;
    final Widget strip = task != null && task.status.isLive
        ? Padding(
            key: ValueKey(task.status),
            padding: const EdgeInsets.only(bottom: 8),
            child: _Strip(room: room, task: task, compact: compact),
          )
        : const SizedBox(width: double.infinity);
    return AnimatedSize(
      duration: Motion.slow,
      curve: Motion.emphasized,
      alignment: Alignment.bottomCenter,
      child: AnimatedSwitcher(
        duration: Motion.medium,
        transitionBuilder: (child, a) => FadeTransition(opacity: a, child: child),
        child: strip,
      ),
    );
  }
}

class _Strip extends StatelessWidget {
  const _Strip({required this.room, required this.task, required this.compact});
  final RoomController room;
  final TaskInfo task;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final holder = task.holderId;
    final holderMember = holder == null ? null : app.member(holder);
    final tone = switch (task.status) {
      RelayStatus.running => const Color(0xFF3BE6C4),
      RelayStatus.paused => c.warning,
      _ => c.accent,
    };

    Widget title(Member? m) {
      final name = holder == null ? '' : app.nameOf(holder);
      return Text(
        switch (task.status) {
          RelayStatus.running => '接力进行中 · $name ${m?.status.label ?? ''}',
          RelayStatus.paused => '已暂停后续投递 · $name 完成当前一轮后停下',
          RelayStatus.awaitingUser => '接力已回到你 · 审阅后可继续发言或结束任务',
          _ => task.status.label,
        },
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text),
      );
    }

    final busy = holderMember?.value.status.isActive ?? false;
    final actions = <Widget>[
      if (task.status == RelayStatus.running && busy && holder != null)
        _ActionButton(
          icon: Icons.cancel_outlined,
          label: '取消当前回合',
          compact: compact,
          onTap: () => app.cancelTurn(holder),
        ),
      if (task.status == RelayStatus.running)
        _ActionButton(
          icon: Icons.pause_rounded,
          label: '暂停后续投递',
          compact: compact,
          onTap: () => room.relay(RelayCommand.pause),
        ),
      if (task.status == RelayStatus.paused)
        _ActionButton(
          icon: Icons.play_arrow_rounded,
          label: '继续',
          compact: compact,
          primary: true,
          onTap: () => room.relay(RelayCommand.resume),
        ),
      _ActionButton(
        icon: task.status == RelayStatus.awaitingUser ? Icons.task_alt_rounded : Icons.stop_rounded,
        label: task.status == RelayStatus.awaitingUser ? '结束任务' : '停止',
        compact: compact,
        danger: task.status != RelayStatus.awaitingUser,
        onTap: () => room.relay(RelayCommand.stop),
      ),
    ];

    return AnimatedContainer(
      duration: Motion.medium,
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: tone.withValues(alpha: 0.4)),
        boxShadow: [BoxShadow(color: tone.withValues(alpha: 0.12), blurRadius: 20)],
      ),
      child: Row(
        children: [
          if (holder != null)
            ValueListenableBuilder<Member>(
              valueListenable: holderMember ?? ValueNotifier(_placeholder(holder)),
              builder: (context, m, _) => MemberAvatar(memberId: holder, size: 30, status: holder == userId ? null : m.status),
            ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (holderMember != null)
                  ValueListenableBuilder<Member>(valueListenable: holderMember, builder: (context, m, _) => title(m))
                else
                  title(null),
                const SizedBox(height: 5),
                Row(
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(end: task.handoffLimit == 0 ? 0 : task.handoffs / task.handoffLimit),
                          duration: Motion.slow,
                          curve: Motion.emphasized,
                          builder: (context, v, _) => LinearProgressIndicator(
                            value: v.clamp(0.0, 1.0),
                            minHeight: 4,
                            backgroundColor: c.divider,
                            valueColor: AlwaysStoppedAnimation(tone),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text('交接 ${task.handoffs}/${task.handoffLimit}', style: monoStyle(context, size: 11, color: c.textTertiary)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          ...actions,
        ],
      ),
    );
  }

  static Member _placeholder(String id) => Member(id: id, name: id, vendor: Vendor.openai, model: '');
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.compact,
    this.primary = false,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool compact;
  final bool primary;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = danger ? c.danger : (primary ? Colors.white : c.text);
    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: Pressable(
        onTap: onTap,
        tooltip: compact ? label : null,
        pressScale: 0.94,
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          height: 30,
          padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
          decoration: BoxDecoration(
            color: primary
                ? c.accent
                : (hi ? (danger ? c.danger.withValues(alpha: 0.12) : c.hover) : Colors.transparent),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: primary ? Colors.transparent : (danger ? c.danger.withValues(alpha: 0.4) : c.paneBorder)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: fg),
              if (!compact) ...[
                const SizedBox(width: 5),
                Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
