import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../members/agent_page.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';

/// 连接「你的发言节点」与右侧「轻量书记员随行卡」的水平细连线。
class RoundScribeConnector extends StatelessWidget {
  const RoundScribeConnector({super.key, this.width = 24});
  final double width;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tint = memberStyle(scribeId).ink(c.isDark);
    return SizedBox(
      width: width,
      height: 24,
      child: CustomPaint(
        painter: _DashConnectorPainter(color: tint.withValues(alpha: c.isDark ? 0.45 : 0.55)),
      ),
    );
  }
}

class _DashConnectorPainter extends CustomPainter {
  const _DashConnectorPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    var x = 2.0;
    while (x < size.width - 7) {
      canvas.drawLine(Offset(x, y), Offset((x + 3.5).clamp(0, size.width - 7), y), paint);
      x += 6.5;
    }
    canvas.drawCircle(Offset(size.width - 3.5, y), 2.8, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_DashConnectorPainter oldDelegate) => oldDelegate.color != color;
}

/// 展示在「你发送的消息节点」右侧的轻量书记员随行记录卡。
///
/// * 默认紧凑呈现本轮最新的 2 条书记员要点（含时间、类别色条、标题与要点，支持 Markdown 文件链接）；
/// * 超过 2 条时一键丝滑展开全部，也可一键直达会议桌双轨「纪要」完整时间轴；
/// * 书记员正在为最新一轮补记时显示轻柔脉动状态。
class RoundScribeCard extends StatefulWidget {
  const RoundScribeCard({
    super.key,
    required this.room,
    required this.entries,
    this.isLatestRound = false,
    this.compact = false,
  });

  final RoomController room;
  final List<MinuteEntry> entries;
  final bool isLatestRound;
  final bool compact;

  @override
  State<RoundScribeCard> createState() => _RoundScribeCardState();
}

class _RoundScribeCardState extends State<RoundScribeCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final tint = memberStyle(scribeId).ink(c.isDark);

    return ValueListenableBuilder<ScribeInfo>(
      valueListenable: app.scribe,
      builder: (context, scribe, _) {
        final entries = widget.entries;
        final live = widget.isLatestRound && scribe.status == ScribeStatus.summarizing;
        if (entries.isEmpty && !live) return const SizedBox.shrink();

        final visible = _expanded || entries.length <= 2
            ? entries
            : entries.sublist(entries.length - 2);
        final hiddenCount = entries.length - visible.length;

        return AnimatedContainer(
          duration: Motion.medium,
          curve: Motion.emphasized,
          padding: EdgeInsets.fromLTRB(11, widget.compact ? 8 : 10, 9, widget.compact ? 8 : 10),
          decoration: BoxDecoration(
            color: Color.alphaBlend(
              tint.withValues(alpha: c.isDark ? 0.08 : 0.06),
              c.paneSolid,
            ),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: tint.withValues(alpha: live ? 0.45 : (c.isDark ? 0.24 : 0.22)),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  GestureDetector(
                    onTap: () => showAgentPage(context, scribeId),
                    child: const MemberAvatar(memberId: scribeId, size: 20, ring: false),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '书记记录',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: tint),
                  ),
                  if (entries.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Tag('${entries.length} 条', color: tint),
                  ],
                  if (live) ...[
                    const SizedBox(width: 6),
                    PulseDot(color: c.warning, size: 6),
                    const SizedBox(width: 4),
                    Text('整理中…', style: TextStyle(fontSize: 10.5, color: c.warning)),
                  ],
                  const Spacer(),
                  IconAction(
                    icon: Icons.history_edu_rounded,
                    size: 22,
                    iconSize: 13.5,
                    tooltip: '在协作面板打开纪要',
                    onTap: () => app.showContext(ContextTab.minutes),
                  ),
                ],
              ),
              if (visible.isNotEmpty) ...[
                const SizedBox(height: 6),
                AnimatedSize(
                  duration: Motion.medium,
                  curve: Motion.emphasized,
                  alignment: Alignment.topCenter,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < visible.length; i++) ...[
                        if (i > 0) Padding(padding: const EdgeInsets.symmetric(vertical: 5), child: Divider(height: 1, color: c.divider)),
                        _ScribeNoteItem(
                          entry: visible[i],
                          compact: widget.compact,
                          onJump: visible[i].refMessageIds.isEmpty
                              ? null
                              : () => widget.room.jumpTo(visible[i].refMessageIds.first),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              if (hiddenCount > 0 || (_expanded && entries.length > 2)) ...[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Pressable(
                    onTap: () => setState(() => _expanded = !_expanded),
                    pressScale: 0.96,
                    builder: (context, hi, _) => Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: tint.withValues(alpha: hi ? 0.18 : 0.1),
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(_expanded ? Icons.unfold_less_rounded : Icons.unfold_more_rounded, size: 12.5, color: tint),
                          const SizedBox(width: 3),
                          Text(
                            _expanded ? '收起早期记录' : '展开全部 ${entries.length} 条记录（+$hiddenCount）',
                            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w500, color: tint),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _ScribeNoteItem extends StatelessWidget {
  const _ScribeNoteItem({required this.entry, required this.compact, this.onJump});
  final MinuteEntry entry;
  final bool compact;
  final VoidCallback? onJump;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final kindColor = switch (entry.kind) {
      MinuteKind.decision => c.accent,
      MinuteKind.handoff => const Color(0xFF3BE6C4),
      MinuteKind.progress => c.info,
      MinuteKind.risk => c.danger,
      MinuteKind.artifact => c.success,
    };
    final bullets = compact ? entry.bullets.take(1).toList() : entry.bullets.take(2).toList();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 2.5,
          height: bullets.isEmpty ? 16 : 30,
          margin: const EdgeInsets.only(top: 3, right: 7),
          decoration: BoxDecoration(color: kindColor.withValues(alpha: 0.78), borderRadius: BorderRadius.circular(2)),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
                Row(
                  children: [
                    Expanded(
                      child: onJump == null
                          ? Text(
                              entry.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: c.text, height: 1.3),
                            )
                          : Pressable(
                              onTap: onJump,
                              tooltip: '跳到关联消息',
                              builder: (context, hi, _) => Text(
                                entry.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: hi ? c.accent : c.text,
                                  height: 1.3,
                                ),
                              ),
                            ),
                    ),
                    const SizedBox(width: 6),
                    Text(clockLabel(entry.alignedAt), style: monoStyle(context, size: 10, color: c.textTertiary)),
                  ],
                ),
              for (final b in bullets)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: MarkdownText(b, fontSize: 11.5, color: c.textSecondary),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
