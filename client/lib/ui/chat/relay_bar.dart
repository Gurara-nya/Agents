import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/backend.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/toast.dart';
import '../widgets/fit_text.dart';

/// 接力 / 讨论状态条：谁在发言（讨论协议下是本阶段的全体发言人）、进度，以及暂停 / 继续 / 停止 / 取消当前回合。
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
        ? KeyedSubtree(
            key: ValueKey(task.status),
            child: _Strip(room: room, task: task, compact: compact),
          )
        : const SizedBox(width: double.infinity);
    return AnimatedSize(
      duration: Motion.slow,
      curve: Motion.emphasized,
      alignment: Alignment.bottomCenter,
      child: AnimatedSwitcher(
        duration: Motion.medium,
        transitionBuilder: (child, a) => SizeTransition(sizeFactor: a, alignment: Alignment.bottomCenter, child: child),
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

    final debate = task.debate;
    final label = task.mode == 'discuss' ? '讨论' : '接力';

    String debateTitle(DebateState d) {
      final speakers = d.phaseMembers.map(app.nameOf).join('、');
      final advocate = d.advocate == null ? '' : '（反方：${app.nameOf(d.advocate!)}）';
      return switch (task.status) {
        RelayStatus.running => '讨论进行中 · ${d.stageLabel} · $speakers$advocate',
        RelayStatus.paused => '已暂停 · ${d.stageLabel}的发言结束后停下',
        RelayStatus.awaitingUser => !d.finished
            ? '讨论中断在${d.stageLabel} · 点「重试本阶段」继续，或直接发新消息重新开始'
            : d.verdict == null
                ? '讨论结束 · 由你来定：直接在输入框回复你的决定'
                : d.verdict!.needsUser
                    ? '讨论结束 · ${app.nameOf(d.verdict!.by ?? d.moderator)} 给出了结论，有几点要你拍板：直接在输入框回复'
                    : '讨论结束 · ${app.nameOf(d.verdict!.by ?? d.moderator)} 给出了结论，点开他的卡片看「往来」',
        _ => task.status.label,
      };
    }

    Widget title(Member? m) {
      final name = holder == null ? '' : app.nameOf(holder);
      return FitText(debate != null
            ? debateTitle(debate)
            : switch (task.status) {
                RelayStatus.running => '$label进行中 · $name ${m?.status.label ?? ''}',
                RelayStatus.paused => '已暂停 · $name 说完这一轮就停下',
                RelayStatus.awaitingUser => '$label完成 · 已交接 ${task.handoffs} 次，随时可追问',
                _ => task.status.label,
              }, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.text), maxLines: compact ? 2 : 1);
    }

    void runAction(Future<void> Function() fn) {
      unawaited(fn().catchError((Object e) {
        if (context.mounted) {
          Toasts.of(context).show('操作失败：$e');
        }
      }));
    }

    List<Widget> buildActions(Member? m) {
      final busy = m?.status.isActive ?? false;
      return [
        if (task.status == RelayStatus.running && busy && holder != null)
          _ActionButton(
            icon: Icons.cancel_outlined,
            label: '停止当前回复',
            compact: compact,
            onTap: () => runAction(() => app.cancelTurn(holder)),
          ),
        if (task.status == RelayStatus.running)
          _ActionButton(
            icon: Icons.pause_rounded,
            label: '暂停',
            compact: compact,
            onTap: () => runAction(() => room.relay(RelayCommand.pause)),
          ),
        if (task.status == RelayStatus.paused)
          _ActionButton(
            icon: Icons.play_arrow_rounded,
            label: '继续',
            compact: compact,
            primary: true,
            onTap: () => runAction(() => room.relay(RelayCommand.resume)),
          ),
        if (task.status == RelayStatus.awaitingUser && debate != null && !debate.finished)
          _ActionButton(
            icon: Icons.replay_rounded,
            label: '重试本阶段',
            compact: compact,
            primary: true,
            onTap: () => runAction(() => room.relay(RelayCommand.retry)),
          ),
        _ActionButton(
          icon: task.status == RelayStatus.awaitingUser ? Icons.task_alt_rounded : Icons.stop_rounded,
          label: task.status == RelayStatus.awaitingUser ? '结束' : '停止',
          compact: compact,
          danger: task.status != RelayStatus.awaitingUser,
          onTap: () => runAction(() => room.relay(RelayCommand.stop)),
        ),
      ];
    }

    // 不设轮数上限，进度没有分母：进行中用流动的进度条，停下来时填满。
    final double? progress = task.status == RelayStatus.running ? null : 1;
    final finished = task.status == RelayStatus.awaitingUser && debate == null;

    Widget content(Member? m) => Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: EdgeInsets.fromLTRB(12, finished ? 4 : 8, 6, finished ? 4 : 8),
          decoration: BoxDecoration(
            color: c.paneSolid,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: c.paneBorder),
          ),
          child: Row(
            children: [
              if (finished)
                Icon(Icons.check_circle_outline_rounded, color: c.success, size: 17)
              else if (debate != null && holder == null && debate.phaseMembers.isNotEmpty && !debate.finished)
                _AvatarStack(ids: debate.phaseMembers)
              else if (holder != null)
                MemberAvatar(memberId: holder, size: 24, status: holder == userId ? null : m?.status),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    title(m),
                    if (!finished) const SizedBox(height: 5),
                    if (!finished) Row(
                      children: [
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: LinearProgressIndicator(
                              value: progress,
                              minHeight: 3,
                              backgroundColor: c.divider,
                              valueColor: AlwaysStoppedAnimation(tone.withValues(alpha: progress == null ? 1 : 0.55)),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (debate != null && debate.issues.isNotEmpty) ...[
                          _IssueCount(debate: debate),
                          const SizedBox(width: 10),
                        ],
                        Text(
                          debate != null ? '已发言 ${debate.usedTurns} 次' : '已交接 ${task.handoffs} 次',
                          style: TextStyle(fontSize: 11, color: c.textTertiary),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              ...buildActions(m),
            ],
          ),
        );

    // 与输入、选人分开，保留整条任务的独立操作区。
    if (holderMember != null) {
      return ValueListenableBuilder<Member>(
        valueListenable: holderMember,
        builder: (context, m, _) => content(m),
      );
    }
    return content(null);
  }
}

/// 本阶段并行发言的成员头像（最多三个，叠放）。
class _AvatarStack extends StatelessWidget {
  const _AvatarStack({required this.ids});
  final List<String> ids;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final shown = ids.take(3).toList();
    return SizedBox(
      width: 24 + (shown.length - 1) * 12,
      height: 24,
      child: Stack(
        children: [
          for (var i = 0; i < shown.length; i++)
            Positioned(
              left: i * 12.0,
              child: DecoratedBox(
                decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: c.paneSolid, width: 1.5)),
                child: MemberAvatar(memberId: shown[i], size: 22),
              ),
            ),
        ],
      ),
    );
  }
}

/// 争点计数：未决 / 阻塞 / 已解决。
class _IssueCount extends StatelessWidget {
  const _IssueCount({required this.debate});
  final DebateState debate;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final open = debate.unresolved.length;
    final blocking = debate.blockingOpen;
    return Tooltip(
      message: '争点 ${debate.issues.length} 条：未决 $open · 阻塞 $blocking · 已解决 ${debate.resolvedCount}',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.bolt_rounded, size: 13, color: blocking > 0 ? c.danger : c.textTertiary),
          const SizedBox(width: 2),
          Text(
            '争点 $open/${debate.issues.length}',
            style: monoStyle(context, size: 11, color: blocking > 0 ? c.danger : c.textTertiary),
          ),
        ],
      ),
    );
  }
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
                Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: fg)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
