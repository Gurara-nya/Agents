import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import 'message_tile.dart';
import 'process_card.dart' show fmtDuration;
import 'round_scribe_card.dart';

String excerpt(String body, {int max = 80}) {
  var cleaned = body.replaceAllMapped(RegExp(r':[\w-]*file-citation\{([^}\n]+)\}'), (m) {
    final raw = m.group(1) ?? '';
    final labelMatch = RegExp(r'''(?:label|title)\s*=\s*(?:"([^"\n]+)"|'([^'\n]+)')''').firstMatch(raw);
    final label = labelMatch?.group(1) ?? labelMatch?.group(2);
    if (label != null && label.trim().isNotEmpty) return ' ${label.trim()} ';
    final pathMatch = RegExp(r'''(?:path|file|href)\s*=\s*(?:"([^"\n]+)"|'([^'\n]+)'|([^\s}]+))''').firstMatch(raw);
    final path = (pathMatch?.group(1) ?? pathMatch?.group(2) ?? pathMatch?.group(3) ?? '').trim();
    if (path.isEmpty) return '';
    final base = path.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).lastOrNull ?? path;
    return ' $base ';
  });
  cleaned = cleaned.replaceAllMapped(
    RegExp(r'\[([^\]\n]+)\]\((?:<[^>\n]+>|[^\s)\n]+(?:\([^\s)\n]*\)[^\s)\n]*)*)\)'),
    (m) => m.group(1) ?? '',
  );
  final t = cleaned.replaceAll(RegExp(r'[`*#>|\[\]]'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= max ? t : '${t.substring(0, max)}…';
}

/// 一轮：你的发言 + 它引发的回复。折叠后只留一行摘要；各自作答用标签页逐个看。
class RoundBlock extends StatelessWidget {
  const RoundBlock({
    super.key,
    required this.room,
    required this.round,
    required this.collapsed,
    required this.compact,
    required this.keyFor,
  });

  final RoomController room;
  final TimelineRound round;
  final bool collapsed;
  final bool compact;
  final GlobalKey Function(String id) keyFor;

  Widget _message(ValueNotifier<Message> n, {Widget? trailing, bool compactIndent = false}) {
    final id = n.value.id;
    final tile = MessageTile(
      notifier: n,
      room: room,
      compact: compact,
      metaTrailing: trailing,
      compactUserIndent: compactIndent,
    );
    return KeyedSubtree(key: keyFor(id), child: room.fresh.contains(id) ? RiseIn(child: tile) : tile);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    return ValueListenableBuilder<ScribeInfo>(
      valueListenable: app.scribe,
      builder: (context, scribe, _) {
        final root = round.root;
        final items = [for (final n in round.items) if (room.visible(n.value)) n];
        final toggle = round.items.isEmpty
            ? null
            : _RoundToggle(collapsed: collapsed, onTap: () => room.setRoundCollapsed(round.id, !collapsed));
        final scribeNotes = room.scribeMinutesForRound(round);
        final isLatestRound = room.rounds.isNotEmpty && room.rounds.last.id == round.id;
        final scribeLive = isLatestRound && scribe.status == ScribeStatus.summarizing;
        final showScribe = root != null && !room.filtering && (scribeNotes.isNotEmpty || scribeLive);

        Widget buildRootRow(ValueNotifier<Message> rootNode) {
          if (!showScribe) return _message(rootNode, trailing: toggle);
          return LayoutBuilder(
            builder: (context, box) {
              final sideBySide = !compact && box.maxWidth >= 680;
              if (!sideBySide) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _message(rootNode, trailing: toggle),
                    Padding(
                      padding: EdgeInsets.fromLTRB(compact ? 4 : 40, 2, 4, 6),
                      child: RoundScribeCard(
                        room: room,
                        entries: scribeNotes,
                        isLatestRound: isLatestRound,
                        compact: true,
                      ),
                    ),
                  ],
                );
              }
              final scribeW = math.min(310.0, math.max(240.0, box.maxWidth * 0.36));
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: _message(rootNode, trailing: toggle, compactIndent: true)),
                  const Padding(padding: EdgeInsets.only(top: 34), child: RoundScribeConnector(width: 22)),
                  SizedBox(
                    width: scribeW,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: RoundScribeCard(room: room, entries: scribeNotes, isLatestRound: isLatestRound),
                    ),
                  ),
                ],
              );
            },
          );
        }

        final children = <Widget>[
          if (root != null)
            if (!room.filtering || room.authorFilter.value.contains(userId))
              buildRootRow(root)
            else
              _RootContext(root: root.value, trailing: toggle),
        ];
        final Widget body;
        final fanoutTargets = <String>{
          if (root != null) ...root.value.to.where((id) => id != userId),
          ...round.authors,
        };
        if (collapsed) {
          body = _RoundSummary(room: room, round: round, onExpand: () => room.setRoundCollapsed(round.id, false));
        } else if (round.mode == SendMode.fanout && !room.filtering && fanoutTargets.length >= 2) {
          body = _FanoutGroup(room: room, round: round, build: _message);
        } else {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [for (final n in items) _message(n)],
          );
        }
        children.add(AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topCenter,
          child: body,
        ));
        return Padding(
          padding: const EdgeInsets.only(bottom: 18),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: children),
        );
      },
    );
  }
}

class _RoundToggle extends StatelessWidget {
  const _RoundToggle({required this.collapsed, required this.onTap});
  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => IconAction(
        icon: collapsed ? Icons.unfold_more_rounded : Icons.unfold_less_rounded,
        size: 22,
        iconSize: 15,
        tooltip: collapsed ? '展开本轮' : '收起本轮',
        onTap: onTap,
      );
}

/// 筛选时你的发言只作为一行上下文出现。
class _RootContext extends StatelessWidget {
  const _RootContext({required this.root, this.trailing});
  final Message root;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(96, 6, 4, 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Flexible(
            child: Text(
              '你 · ${clockLabel(root.createdAt)}　${excerpt(root.body, max: 60)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 12, color: c.textTertiary),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// 折叠后的一轮：谁回复了、几条、历时，以及最后一句。
class _RoundSummary extends StatelessWidget {
  const _RoundSummary({required this.room, required this.round, required this.onExpand});
  final RoomController room;
  final TimelineRound round;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(round.items),
      builder: (context, _) {
        final app = AppScope.of(context);
        final c = context.colors;
        final authors = round.authors;
        final replies = round.replies.toList();
        final last = replies.lastOrNull;
        final names = authors.map(app.nameOf).join('、');
        final span = round.last.difference(round.start).inMilliseconds;
        final head = round.active
            ? '$names 正在回复…'
            : authors.isEmpty
                ? '${round.items.length} 条系统事件'
                : '$names · ${replies.length} 条回复${span > 1500 ? ' · 历时 ${fmtDuration(span)}' : ''}';
        return Pressable(
          onTap: onExpand,
          pressScale: 0.99,
          builder: (context, hi, _) => AnimatedContainer(
            duration: Motion.fast,
            margin: const EdgeInsets.only(top: 2),
            padding: const EdgeInsets.fromLTRB(10, 8, 12, 8),
            decoration: BoxDecoration(
              color: hi ? c.hover : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                _AvatarRow(ids: authors),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        head,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: c.textSecondary),
                      ),
                      if (last != null && room.effectiveBodyOf(last).isNotEmpty)
                        Text(
                          '${app.nameOf(last.authorId)}：${excerpt(room.effectiveBodyOf(last))}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: c.textTertiary),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text('展开', style: TextStyle(fontSize: 12, color: hi ? c.text : c.accent)),
                Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: hi ? c.text : c.accent),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _AvatarRow extends StatelessWidget {
  const _AvatarRow({required this.ids});
  final List<String> ids;

  @override
  Widget build(BuildContext context) {
    final shown = ids.take(4).toList();
    if (shown.isEmpty) {
      return Icon(Icons.notes_rounded, size: 18, color: context.colors.textTertiary);
    }
    const size = 22.0, step = 14.0;
    return SizedBox(
      width: size + step * (shown.length - 1),
      height: size,
      child: Stack(
        children: [
          for (var i = 0; i < shown.length; i++)
            Positioned(left: i * step, child: MemberAvatar(memberId: shown[i], size: size, ring: false)),
        ],
      ),
    );
  }
}

/// 各自作答：多位成员的独立回答放在标签页里，逐个查看、互不干扰。
class _FanoutGroup extends StatefulWidget {
  const _FanoutGroup({required this.room, required this.round, required this.build});
  final RoomController room;
  final TimelineRound round;
  final Widget Function(ValueNotifier<Message> n, {Widget? trailing}) build;

  @override
  State<_FanoutGroup> createState() => _FanoutGroupState();
}

class _FanoutGroupState extends State<_FanoutGroup> {
  String? _selected;

  @override
  void initState() {
    super.initState();
    widget.room.highlight.addListener(_onJump);
  }

  @override
  void didUpdateWidget(covariant _FanoutGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.room, widget.room)) {
      oldWidget.room.highlight.removeListener(_onJump);
      widget.room.highlight.addListener(_onJump);
    }
  }

  @override
  void dispose() {
    widget.room.highlight.removeListener(_onJump);
    super.dispose();
  }

  void _onJump() {
    final id = widget.room.highlight.value;
    if (id == null) return;
    final m = widget.round.items.where((n) => n.value.id == id).firstOrNull?.value;
    // 成员之间的交流不在标签页里，一直可见，不用切换。
    if (m != null && !m.isEvent && _isAnswer(m) && m.authorId != _selected) setState(() => _selected = m.authorId);
  }

  /// 直接回答你这条消息的回复（放进标签页）；其余成员回复是成员之间的交流，按时间列在标签页下面。
  bool _isAnswer(Message m) {
    final root = widget.round.root?.value.id;
    return m.replyToId == null || root == null || widget.room.effectiveMessageId(m.replyToId!) == root;
  }

  @override
  Widget build(BuildContext context) {
    final listenables = <Listenable>[
      if (widget.round.root != null) widget.round.root!,
      ...widget.round.items,
    ];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) {
        final rootMsg = widget.round.root?.value;
        final answers = [
          for (final n in widget.round.items)
            if (!n.value.isEvent && _isAnswer(n.value)) n,
        ];
        final exchange = [
          for (final n in widget.round.items)
            if (!n.value.isEvent && !_isAnswer(n.value)) n,
        ];
        final authors = <String>[
          ...{
            if (rootMsg != null) ...rootMsg.to.where((id) => id != userId),
            // 被点名来帮忙、但你没有请 TA 回答的成员只出现在下面的交流里。
            for (final n in answers) n.value.authorId,
          },
        ];
        if (authors.isEmpty) authors.addAll(widget.round.authors);
        final sel = _selected != null && authors.contains(_selected) ? _selected! : authors.first;
        final mine = [
          for (final n in answers)
            if (n.value.authorId == sel) n,
        ];
        final events = [
          for (final n in widget.round.items)
            if (n.value.isEvent && widget.room.visible(n.value)) n,
        ];
        final delivery = rootMsg?.deliveryRecords[sel];
        final deliveryState = rootMsg?.deliveries[sel];
        final waitingLabel = switch (delivery?.state ?? deliveryState?.name) {
          'working' => '正在准备回复…',
          'delivered' => '已送达，等待回复…',
          'failed' => '投递失败${delivery?.error != null ? '：${delivery!.error}' : ''}',
          _ => '排队等待回复…',
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 2),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text('各自作答', style: TextStyle(fontSize: 11.5, color: context.colors.textTertiary)),
                  ),
                  for (final a in authors)
                    _FanoutTab(
                      memberId: a,
                      selected: a == sel,
                      streaming: answers.any((n) => n.value.authorId == a && n.value.isStreaming) ||
                          (answers.every((n) => n.value.authorId != a) &&
                              (rootMsg?.deliveries[a] == DeliveryState.working || rootMsg?.deliveries[a] == DeliveryState.queued)),
                      pending: !answers.any((n) => n.value.authorId == a),
                      onTap: () => setState(() => _selected = a),
                    ),
                ],
              ),
            ),
            // 使用单分支入场过渡，避免 AnimatedSwitcher 同时保留新旧分支引发 GlobalKey 冲突。
            mine.isNotEmpty
                ? FadeSlideIn(
                    key: ValueKey('fanout:$sel'),
                    offset: const Offset(0, 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [for (final n in mine) widget.build(n)],
                    ),
                  )
                : Container(
                    key: ValueKey('placeholder:$sel'),
                    margin: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: context.colors.card,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: context.colors.divider),
                    ),
                    child: Row(
                      children: [
                        MemberAvatar(memberId: sel, size: 28, ring: true),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '${AppScope.of(context).nameOf(sel)} · $waitingLabel',
                            style: TextStyle(fontSize: 12.5, color: context.colors.textSecondary),
                          ),
                        ),
                        TypingDots(color: memberStyle(sel).ink(context.colors.isDark), size: 3.5),
                      ],
                    ),
                  ),
            // 成员之间的点名往来（交流 / 质疑 / 求助及其回应）按时间连着看，不拆进各人的标签页。
            if (exchange.isNotEmpty) ...[
              _ExchangeHeader(count: exchange.length, live: exchange.any((n) => n.value.isStreaming)),
              for (final n in exchange) widget.build(n),
            ],
            for (final n in events) widget.build(n),
          ],
        );
      },
    );
  }
}

/// 各自作答下方“成员之间的交流”分隔行。
class _ExchangeHeader extends StatelessWidget {
  const _ExchangeHeader({required this.count, required this.live});
  final int count;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 12, 10, 2),
      child: Row(
        children: [
          Icon(Icons.forum_outlined, size: 13, color: live ? c.accent : c.textTertiary),
          const SizedBox(width: 6),
          Text(
            '成员之间的交流 · $count 条',
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: live ? c.accent : c.textTertiary),
          ),
          const SizedBox(width: 8),
          Expanded(child: Container(height: 1, color: c.divider)),
        ],
      ),
    );
  }
}

class _FanoutTab extends StatelessWidget {
  const _FanoutTab({
    required this.memberId,
    required this.selected,
    required this.streaming,
    this.pending = false,
    required this.onTap,
  });
  final String memberId;
  final bool selected;
  final bool streaming;
  final bool pending;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final ink = memberStyle(memberId).ink(c.isDark);
    return Pressable(
      onTap: onTap,
      pressScale: 0.95,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        height: 28,
        padding: const EdgeInsets.fromLTRB(3, 0, 10, 0),
        decoration: BoxDecoration(
          color: selected ? c.selection : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MemberAvatar(memberId: memberId, size: 22, ring: streaming, status: streaming ? MemberStatus.streaming : null),
            const SizedBox(width: 6),
            Text(
              app.nameOf(memberId),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                color: selected ? c.text : (pending ? c.textTertiary : c.textSecondary),
              ),
            ),
            if (streaming) ...[const SizedBox(width: 6), TypingDots(color: ink, size: 3.5)],
          ],
        ),
      ),
    );
  }
}
