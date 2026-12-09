import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/clamped.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';

/// 点名方式的颜色：质疑用警示色、求助用信息色、交流用中性色（成员颜色只表示身份）。
Color callTone(AppColors c, CallIntent intent) => switch (intent) {
      CallIntent.challenge => c.warning,
      CallIntent.ask => c.info,
      CallIntent.talk => c.textSecondary,
    };

IconData callIcon(CallIntent intent) => switch (intent) {
      CallIntent.challenge => Icons.bolt_rounded,
      CallIntent.ask => Icons.help_outline_rounded,
      CallIntent.talk => Icons.forum_outlined,
    };

/// 成员卡片头部的往来标注：“回应 Astra 的质疑”“收到 Sol 的回应”。没有往来时为 null。
Widget? callHeaderTag(BuildContext context, Message m) {
  final app = AppScope.of(context);
  final c = context.colors;
  if (m.callReply case final r?) {
    return Tooltip(
      message: r.wakes ? '这条回复会交回 ${app.nameOf(r.caller)}，并唤醒 TA 继续' : '这条回复交给 ${app.nameOf(r.caller)}',
      child: Tag(r.intent.answerPhrase(app.nameOf(r.caller)), color: callTone(c, r.intent), icon: Icons.reply_rounded),
    );
  }
  if (m.callFollowUp case final f?) {
    return Tag(
      f.intent.followUpPhrase(app.nameOf(f.withMember)),
      color: callTone(c, f.intent),
      icon: Icons.subdirectory_arrow_right_rounded,
    );
  }
  return null;
}

/// 回合里的点名：成员调用 send_message 点名其他成员交流 / 质疑 / 求助。
/// 显示方式、对象、说了什么，以及每位被点名者的进度（排队 / 正在回应 / 已回应，可跳到回应）。
class MemberCallBlock extends StatelessWidget {
  const MemberCallBlock({super.key, required this.room, required this.post, this.compact = false});

  final RoomController room;
  final Message post;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final call = post.call;
    if (call == null) return const SizedBox.shrink();
    final tone = callTone(c, call.intent);
    final targets = call.targets.isEmpty ? [for (final t in post.to) if (t != userId) t] : call.targets;
    final names = targets.map(app.nameOf).join('、');
    return Container(
      key: ValueKey('member-call:${post.id}'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: c.isDark ? 0.09 : 0.06),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: tone.withValues(alpha: 0.6), width: 2.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(callIcon(call.intent), size: 13, color: tone),
                  const SizedBox(width: 5),
                  Text(
                    call.intent.phrase(names),
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: tone),
                  ),
                ],
              ),
              for (final t in targets) _TargetProgress(room: room, post: post, target: t, expectReply: call.expectReply),
            ],
          ),
          if (post.body.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            ClampedContent(
              maxHeight: 180,
              enabled: !room.fresh.contains(post.id),
              child: SelectionArea(child: MarkdownText(post.body, room: room, memberId: post.authorId, fontSize: 13)),
            ),
          ],
        ],
      ),
    );
  }
}

/// 一位被点名者的进度；回应出来后点一下跳过去。
class _TargetProgress extends StatelessWidget {
  const _TargetProgress({required this.room, required this.post, required this.target, required this.expectReply});

  final RoomController room;
  final Message post;
  final String target;
  final bool expectReply;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final record = post.deliveryRecords[target];
    final state = record?.state ?? post.deliveries[target]?.name;
    final replyId = record?.replyId;
    final name = app.nameOf(target);
    final (String label, Color color) = switch (state) {
      'done' => ('$name 已回应', c.success),
      'working' || 'running' || 'preparing' || 'delivered' => ('$name 正在回应…', c.accent),
      'failed' || 'uncertain' => ('$name 没能回应', c.danger),
      'cancelled' => ('已取消', c.textTertiary),
      _ => ('$name 排队中', c.textTertiary),
    };
    final open = replyId != null && room.byId(replyId) != null;
    final text = Text(
      open ? '$label · 查看' : label,
      style: TextStyle(fontSize: 11, color: open ? c.accent : color),
    );
    if (!open) {
      return Tooltip(message: expectReply ? 'TA 的回复会交回并唤醒发起者' : 'TA 的回复会交给发起者', child: text);
    }
    return Pressable(
      onTap: () => unawaited(room.jumpTo(replyId)),
      tooltip: '跳到 $name 的回应',
      builder: (context, hi, _) => AnimatedOpacity(duration: Motion.fast, opacity: hi ? 0.7 : 1, child: text),
    );
  }
}
