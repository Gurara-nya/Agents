import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme.dart';
import '../../core/motion.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/toast.dart';

/// A queued message remains actionable even if its timeline card is above
/// the viewport, inside a collapsed round, or covered by the keyboard.
class QueueBar extends StatelessWidget {
  const QueueBar({super.key, required this.room});
  final RoomController room;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<Message>>(
    valueListenable: room.queue,
    builder: (context, queue, _) {
      final c = context.colors;
      final app = AppScope.read(context);
      String label(Message m) {
        final recipients = m.deliveries.entries
            .where((e) => e.value == DeliveryState.queued)
            .map((e) => app.nameOf(e.key))
            .join('、');
        return '$recipients · ${m.body.isEmpty ? '附件' : m.body}';
      }

      return AnimatedSize(
        duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
        curve: Motion.emphasized,
        alignment: Alignment.bottomCenter,
        child: queue.isEmpty
            ? const SizedBox(width: double.infinity)
            : Row(
                children: [
                  Icon(Icons.schedule_rounded, size: 14, color: c.textSecondary),
                  const SizedBox(width: 5),
                  Expanded(
                    child: PopupMenuButton<Message>(
                      tooltip: '查看排队消息，选择要撤回的一条',
                      onSelected: (msg) => unawaited(removeTimelineMessage(context, room, msg, recall: true)),
                      itemBuilder: (_) => [
                        const PopupMenuItem(enabled: false, child: Text('选择要取消排队的消息')),
                        for (final m in queue.reversed)
                          PopupMenuItem(
                            value: m,
                            child: Text(label(m), maxLines: 2, overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      child: Row(
                        children: [
                          Text('排队 ${queue.length}', style: TextStyle(fontSize: 12, color: c.textSecondary)),
                          Icon(Icons.expand_more_rounded, size: 16, color: c.textSecondary),
                          Expanded(
                            child: Text(
                              label(queue.first),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: c.textSecondary),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  MessageActionButton(room: room, message: queue.first, quick: true),
                ],
              ),
      );
    },
  );
}

class MessageActionButton extends StatelessWidget {
  const MessageActionButton({super.key, required this.room, required this.message, this.quick = false});
  final bool quick;
  final RoomController room;
  final Message message;

  @override
  Widget build(BuildContext context) {
    if (message.canRecall && room.capabilities.recallMessages) {
      return Pressable(
        key: ValueKey('${quick ? 'quick-' : ''}recall-${message.id}'),
        tooltip: '仅取消尚未开始的投递',
        onTap: () => unawaited(removeTimelineMessage(context, room, message, recall: true)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
          child: Text(
            message.deliveries.values.every((s) => s == DeliveryState.queued) ? '撤回' : '取消排队',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: context.colors.accent),
          ),
        ),
      );
    }
    if (!message.canDelete || !room.capabilities.deleteMessages) return const SizedBox.shrink();
    return IconAction(
      key: ValueKey('delete-${message.id}'),
      icon: Icons.delete_outline_rounded,
      size: 28,
      iconSize: 16,
      tooltip: message.isUser ? '删除消息' : '删除答复',
      onTap: () => unawaited(removeTimelineMessage(context, room, message)),
    );
  }
}

Future<void> removeTimelineMessage(BuildContext context, RoomController room, Message m, {bool recall = false}) async {
  final toast = Toasts.of(context);
  final app = AppScope.read(context);
  if (!recall) {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(m.isUser ? '删除这条消息？' : '删除这条答复？'),
        content: Text(m.isUser ? '所有设备上的圆桌记录都会同步删除这条消息，已有答复保留。此操作无法撤销。' : '所有设备上的圆桌记录都会同步删除这张答复卡片。其他答复和已执行的操作不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.colors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!context.mounted || confirmed != true) return;
  }
  try {
    final result = await room.removeMessage(m.id, recall: recall);
    if (recall && result.removedIds.isNotEmpty) {
      toast.show(
        '已撤回，排队已取消',
        actionLabel: m.body.isEmpty ? null : '重新编辑文字',
        onAction: () {
          if (app.roomController == room) {
            app.composerInsert.value = m.body;
          } else {
            toast.show('请先回到原圆桌');
          }
        },
      );
      return;
    }
    toast.show(!recall ? (m.isUser ? '消息已删除' : '答复已删除') : '已取消 ${result.cancelled.length} 个排队任务，已开始的继续执行');
  } on Object catch (e) {
    toast.show('${recall ? '撤回' : '删除'}失败 · $e');
  }
}
