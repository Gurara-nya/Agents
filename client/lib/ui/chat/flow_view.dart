import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/shared_clock.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../../state/turn_process.dart';
import '../process/process_views.dart';
import '../process/turn_detail.dart';
import '../windows/app_windows.dart';
import '../widgets/clamped.dart';
import '../widgets/common.dart';
import '../widgets/flow_graph.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';
import 'round_block.dart' show excerpt;
import 'round_scribe_card.dart';

/// 流程视图：不分左右，自上而下。
///
/// * 你的每次发言是一个大节点；
/// * 每条成员回复是一张小卡片：状态、token、用时、最近几步工作过程和回复摘要；
/// * 谁回复谁、谁把接力交给谁，用带箭头的连线表示（线上标出“交接 n/上限”“互评 n”）；
/// * 点卡片打开这一轮的完整工作过程。
class FlowRound extends StatelessWidget {
  const FlowRound({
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

  @override
  Widget build(BuildContext context) {
    final listen = <Listenable>[...round.items, ?round.root];
    return ListenableBuilder(listenable: Listenable.merge(listen), builder: (context, _) => _build(context));
  }

  Widget _build(BuildContext context) {
    final c = context.colors;
    final mode = round.mode;
    final replies = [
      for (final n in round.items)
        if (!n.value.isEvent && n.value.authorId != userId) n,
    ];
    final events = [for (final n in round.items) if (n.value.isEvent) n.value];
    final handoffs = [for (final e in events) if (e.meta['type'] == 'handoff') e];
    final captions = [
      for (final e in events)
        if (e.meta['type'] != 'handoff' && room.showEvents.value) e.body,
    ];
    final filter = room.authorFilter.value;

    final nodes = <Widget>[];
    final edges = <FlowEdge>[];
    final root = round.root;
    final scribeNotes = room.scribeMinutesForRound(round);
    final isLatestRound = room.rounds.isNotEmpty && room.rounds.last.id == round.id;
    final scribeLive = isLatestRound && AppScope.of(context).scribe.value.status == ScribeStatus.summarizing;
    final hasScribe = root != null && (scribeNotes.isNotEmpty || scribeLive);

    Widget buildRoot() {
      if (root == null) {
        return _Pill(icon: Icons.notes_rounded, text: captions.isEmpty ? '成员发言' : captions.first);
      }
      final rootCard = KeyedSubtree(
        key: keyFor(root.value.id),
        child: _RootNode(
          room: room,
          message: root,
          round: round,
          collapsed: collapsed,
          captions: captions,
        ),
      );
      if (!hasScribe) return rootCard;
      return LayoutBuilder(
        builder: (context, box) {
          final sideBySide = !compact && box.maxWidth >= 680;
          final scribeCard = RoundScribeCard(
            room: room,
            entries: scribeNotes,
            isLatestRound: isLatestRound,
            compact: !sideBySide,
          );
          if (!sideBySide) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [rootCard, const SizedBox(height: 8), scribeCard],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 6, child: rootCard),
              const Padding(padding: EdgeInsets.only(top: 18), child: RoundScribeConnector()),
              Expanded(flex: 4, child: scribeCard),
            ],
          );
        },
      );
    }

    nodes.add(FlowNode(
      id: 'root',
      level: 0,
      shape: root == null ? FlowNodeShape.pill : FlowNodeShape.wide,
      child: buildRoot(),
    ));

    if (collapsed) {
      final authors = round.authors;
      final span = round.last.difference(round.start).inMilliseconds;
      nodes.add(FlowNode(
        id: 'summary',
        level: 1,
        shape: FlowNodeShape.pill,
        child: Pressable(
          onTap: () => room.setRoundCollapsed(round.id, false),
          pressScale: 0.97,
          builder: (context, hi, _) => _Pill(
            highlighted: hi,
            leading: _Avatars(ids: authors),
            text: authors.isEmpty
                ? '${round.items.length} 条事件 · 展开'
                : '${replies.length} 条回复${span > 1500 ? ' · 历时 ${fmtMs(span)}' : ''} · 展开',
          ),
        ),
      ));
      edges.add(const FlowEdge('root', 'summary'));
    } else {
      final level = <String, int>{};
      final byId = {for (final n in replies) n.value.id: n};
      // 按拓扑结构预先统计同一父节点下的并行分支数：决定卡片列宽，不随流式结束而跳变。
      final parentByMsg = <String, String?>{};
      final childrenCount = <String, int>{};
      for (final n in replies) {
        final m = n.value;
        final parent = m.replyToId != null && byId.containsKey(m.replyToId) ? m.replyToId : null;
        parentByMsg[m.id] = parent;
        final key = parent ?? 'root';
        childrenCount[key] = (childrenCount[key] ?? 0) + 1;
      }
      final fanoutTargetCount = root == null ? 0 : root.value.to.where((id) => id != userId).length;
      final isParallelFanout = mode == SendMode.fanout &&
          (fanoutTargetCount >= 2 || (childrenCount['root'] ?? 0) >= 2);

      final usedHandoffs = <String>{};
      var hop = 0;
      for (final n in replies) {
        final m = n.value;
        final parent = parentByMsg[m.id];
        level[m.id] = parent == null ? 1 : level[parent]! + 1;
        String? label;
        if (parent != null) {
          hop++;
          final from = byId[parent]!.value.authorId;
          final ev = handoffs
                  .where((e) =>
                      !usedHandoffs.contains(e.id) &&
                      e.meta['fromMessageId'] == parent &&
                      e.meta['toMessageId'] == m.id)
                  .firstOrNull ??
              handoffs
                  .where((e) =>
                      !usedHandoffs.contains(e.id) &&
                      ((e.meta['toMessageId'] == m.id) ||
                          (e.meta['fromMessageId'] == parent && e.meta['to'] == m.authorId)))
                  .firstOrNull ??
              handoffs
                  .where((e) => !usedHandoffs.contains(e.id) && e.meta['from'] == from && e.meta['to'] == m.authorId)
                  .firstOrNull;
          if (ev != null) usedHandoffs.add(ev.id);
          final numHop = ev?.meta['n'] ?? hop;
          final limit = ev?.meta['limit'];
          label = mode == SendMode.discuss ? '互评 $numHop' : '交接 $numHop${limit == null ? '' : '/$limit'}';
        }
        final ink = memberStyle(m.authorId).ink(c.isDark);
        edges.add(FlowEdge(parent ?? 'root', m.id, label: label, color: ink, live: m.isStreaming));
        // 卡片列宽从诞生起即由拓扑固定（并行各自作答占 1 列并排，其余非窄屏固定占 2 列展示过程 + 回复），
        // 彻底消除流式结束时 1 列跳变 2 列引发的整图重排。
        final wide = !compact && !isParallelFanout;
        nodes.add(FlowNode(
          id: m.id,
          level: level[m.id]!,
          span: wide ? 2 : 1,
          child: KeyedSubtree(
            key: keyFor(m.id),
            child: FlowCard(
              room: room,
              message: n,
              dimmed: filter.isNotEmpty && !filter.contains(m.authorId),
              compact: compact,
              wide: wide,
            ),
          ),
        ));
      }
      // 接力 / 互评结束：交回给你。
      final last = replies.lastOrNull?.value;
      final back = handoffs.where((e) => e.meta['to'] == userId).lastOrNull;
      final relayed = mode == SendMode.relay || mode == SendMode.discuss;
      if (last != null && !last.isStreaming && (back != null || (relayed && last.to.contains(userId)))) {
        final n = back?.meta['n'], limit = back?.meta['limit'];
        nodes.add(FlowNode(
          id: 'end',
          level: (level[last.id] ?? 1) + 1,
          shape: FlowNodeShape.pill,
          child: const _Pill(icon: Icons.assignment_return_outlined, text: '交回给你 · 等你审阅', accent: true),
        ));
        edges.add(FlowEdge(last.id, 'end', label: n == null ? null : '交接 $n${limit == null ? '' : '/$limit'}'));
      }
    }

    final fanoutCols = root == null
        ? 2
        : root.value.to.where((id) => id != userId).length.clamp(2, 3);
    final fixedCols = compact
        ? 1
        : (mode == SendMode.fanout && fanoutCols >= 2 ? fanoutCols : null);

    return Padding(
      padding: const EdgeInsets.only(bottom: 34),
      child: FlowGraph(
        edges: edges,
        edgeColor: c.textTertiary,
        labelStyle: TextStyle(fontSize: 11, color: c.textSecondary, fontFamily: AppFonts.family, fontFamilyFallback: AppFonts.fallback),
        labelBackground: c.paneSolid,
        // 稳定网格排列 + 连续平滑位移 + 避障正交圆角连线。
        packed: true,
        fixedColumns: fixedCols,
        nodeWidth: compact ? 2000 : 300,
        minNodeWidth: compact ? 260 : 248,
        wideWidth: hasScribe && !compact ? 940 : 640,
        hGap: compact ? 16 : 64,
        vGap: 44,
        children: nodes,
      ),
    );
  }
}

/// 你的发言：大节点。显示发送方式、收件人顺序、正文和本轮的系统事件。
class _RootNode extends StatelessWidget {
  const _RootNode({
    required this.room,
    required this.message,
    required this.round,
    required this.collapsed,
    required this.captions,
  });

  final RoomController room;
  final ValueNotifier<Message> message;
  final TimelineRound round;
  final bool collapsed;
  final List<String> captions;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = message.value;
    final mode = round.mode;
    final to = m.to.where((id) => id != userId).toList();
    final fresh = room.fresh.contains(m.id);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(c.accent.withValues(alpha: c.isDark ? 0.13 : 0.07), c.paneSolid),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.accent.withValues(alpha: c.isDark ? 0.3 : 0.22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const MemberAvatar(memberId: userId, size: 26, ring: false),
              const SizedBox(width: 8),
              Text('你', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: c.text)),
              const SizedBox(width: 8),
              Text(clockLabel(m.createdAt), style: monoStyle(context, size: 11, color: c.textTertiary)),
              if (mode != null) ...[
                const SizedBox(width: 8),
                Tag(mode.label, color: c.accent),
              ],
              if (to.isNotEmpty) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    mode == SendMode.relay ? to.map(app.nameOf).join(' → ') : '→ ${to.map(app.nameOf).join('、')}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: c.textSecondary),
                  ),
                ),
              ] else
                const Spacer(),
              if (to.isNotEmpty) const SizedBox(width: 4),
              if (round.items.isNotEmpty)
                IconAction(
                  icon: collapsed ? Icons.unfold_more_rounded : Icons.unfold_less_rounded,
                  size: 26,
                  iconSize: 15,
                  tooltip: collapsed ? '展开本轮' : '收起本轮',
                  onTap: () => room.setRoundCollapsed(round.id, !collapsed),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(left: 2, right: 6),
            child: ClampedContent(
              maxHeight: 150,
              enabled: !fresh,
              child: MarkdownText(m.body, fontSize: 14),
            ),
          ),
          for (final t in captions)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 2),
              child: Row(
                children: [
                  Icon(Icons.subdirectory_arrow_right_rounded, size: 13, color: c.textTertiary),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(t, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 成员回复卡片：谁 → 给谁、状态、token / 用时 / 工具 / 文件，最近几步工作过程，回复摘要。
class FlowCard extends StatefulWidget {
  const FlowCard({
    super.key,
    required this.room,
    required this.message,
    this.dimmed = false,
    this.compact = false,
    this.wide = false,
  });
  final RoomController room;
  final ValueNotifier<Message> message;
  final bool dimmed;
  final bool compact;

  /// 完成后放大：占两列，右半边是完整回复。
  final bool wide;

  @override
  State<FlowCard> createState() => _FlowCardState();
}

class _FlowCardState extends State<FlowCard> {
  TurnProcess? _p;
  String? _key;
  bool _listeningClock = false;

  void _onClockTick() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(FlowCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bind();
  }

  /// processRef 可能随消息更新才出现：0.6/0.7 宿主直接附带 summary 时免去逐卡拉取步骤。
  void _bind() {
    final ref = widget.message.value.processRef;
    final key = ref?.turnKey;
    if (key == null) return;
    if (key == _key) {
      if (ref?.summary != null) _p?.adoptSummary(ref!.summary!);
      return;
    }
    _key = key;
    _p = widget.room.process(key, initialSummary: ref?.summary);
    if (ref?.summary == null) {
      unawaited(_p!.ensureSteps());
    }
  }

  @override
  void dispose() {
    if (_listeningClock) {
      SharedClock.instance.removeListener(_onClockTick);
      _listeningClock = false;
    }
    super.dispose();
  }

  void _syncClock(bool live) {
    if (live && !_listeningClock) {
      SharedClock.instance.addListener(_onClockTick);
      _listeningClock = true;
    } else if (!live && _listeningClock) {
      SharedClock.instance.removeListener(_onClockTick);
      _listeningClock = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: Listenable.merge([widget.message, ?_p]),
        builder: (context, _) {
          if (_key == null && widget.message.value.processRef != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(_bind);
            });
          }
          return _card(context);
        },
      ),
    );
  }

  Widget _card(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = widget.message.value;
    final p = _p;
    final (status, tone, live) = turnStatus(context, m, p);
    _syncClock(live);
    final style = memberStyle(m.authorId, name: app.nameOf(m.authorId));
    final ink = style.ink(c.isDark);
    final run = p?.panel?.run;
    final sum = p?.summary;
    final startedAt = run?.startedAt ?? sum?.startedAt;
    final durationMs = run?.durationMs ?? sum?.durationMs;
    final elapsed = live && startedAt != null ? DateTime.now().difference(startedAt).inMilliseconds : durationMs;
    final usage = p?.usage;
    final tools = p?.panel?.group('tools')?.count ?? sum?.counts.tools ?? m.toolCalls.length;
    final changed = p?.changedFileCount ?? 0;
    final metrics = [
      if (usage?.tokens != null) '${fmtTokens(usage!.tokens!)} tokens',
      if (usage?.contextRatio != null) '上下文 ${(usage!.contextRatio! * 100).round()}%',
      if (elapsed != null) fmtMs(elapsed),
      if (tools > 0) '$tools 工具',
      if (changed > 0) '$changed 文件',
    ];
    final recent = p?.recent(widget.wide ? 5 : 4) ?? const <ProcessStep>[];
    final to = m.to.where((id) => id.isNotEmpty).toList();
    final card = Color.alphaBlend(c.card, c.paneSolid);

    final flowBadges = turnFlowBadges(context, widget.room, m, p);
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            MemberAvatar(
              memberId: m.authorId,
              name: app.nameOf(m.authorId),
              size: 28,
              status: live ? MemberStatus.streaming : null,
              ring: live,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    app.nameOf(m.authorId),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: ink, height: 1.2),
                  ),
                  if (to.isNotEmpty)
                    Text(
                      '→ ${to.map(app.nameOf).join('、')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: c.textTertiary, height: 1.3),
                    ),
                ],
              ),
            ),
            if (live) ...[
              StopTurnButton(
                memberId: m.authorId,
                roomId: widget.room.roomId,
                turnKey: m.processRef?.turnKey,
                compact: true,
              ),
              const SizedBox(width: 5),
            ],
            _MiniStatus(label: status, color: tone, live: live),
          ],
        ),
        if (flowBadges.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 5,
            runSpacing: 4,
            children: [
              for (final (label, tint, icon) in flowBadges) Tag(label, color: tint, icon: icon),
            ],
          ),
        ],
      ],
    );

    final process = <Widget>[
      if (metrics.isNotEmpty) ...[
        const SizedBox(height: 7),
        Text(
          metrics.join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: monoStyle(context, size: 10.5, color: c.textTertiary),
        ),
      ],
      if (recent.isNotEmpty || (p == null && m.toolCalls.isNotEmpty)) ...[
        const SizedBox(height: 7),
        Container(
          padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
          decoration: BoxDecoration(
            color: c.isDark ? Colors.white.withValues(alpha: 0.03) : Colors.black.withValues(alpha: 0.025),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (p != null)
                for (final s in recent) _RecentRow(p: p, step: s, ink: ink)
              else
                for (final t in m.toolCalls.reversed.take(4).toList().reversed) _LegacyRow(call: t, ink: ink),
            ],
          ),
        ),
      ] else if (p != null && !p.stepsLoaded && p.summary == null) ...[
        const SizedBox(height: 8),
        TypingDots(color: c.textTertiary, size: 4),
      ],
    ];

    Widget footer(bool hi) => Row(
          children: [
            Text(clockLabel(m.createdAt), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
            if (m.artifactIds.isNotEmpty) ...[
              const SizedBox(width: 8),
              Icon(Icons.difference_outlined, size: 12, color: c.textTertiary),
              Text(' ${m.artifactIds.length}', style: monoStyle(context, size: 10.5, color: c.textTertiary)),
            ],
            const Spacer(),
            Text(AppWindows.instance.supported ? '新窗口查看' : '完整过程', style: TextStyle(fontSize: 11.5, color: hi ? c.text : c.accent)),
            Icon(
              AppWindows.instance.supported ? Icons.open_in_new_rounded : Icons.chevron_right_rounded,
              size: 14,
              color: hi ? c.text : c.accent,
            ),
          ],
        );

    Widget body(bool hi) {
      if (widget.wide) {
        final hasBody = m.body.trim().isNotEmpty;
        // 固定双栏卡片：左栏状态与工作过程，右栏实时/完整回复；尺寸随内容连续平滑过渡。
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 5,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [header, ...process, const SizedBox(height: 8), footer(hi)],
              ),
            ),
            Expanded(
              flex: 7,
              child: Container(
                margin: const EdgeInsets.only(left: 12),
                padding: const EdgeInsets.only(left: 12),
                decoration: BoxDecoration(border: Border(left: BorderSide(color: c.divider))),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(
                          m.isStreaming ? '实时回复' : '回复',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.textTertiary),
                        ),
                        if (m.isStreaming) ...[
                          const SizedBox(width: 6),
                          TypingDots(color: ink, size: 3.5),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    AnimatedSwitcher(
                      duration: Motion.medium,
                      switchInCurve: Motion.emphasizedDecel,
                      layoutBuilder: (current, previous) => Stack(
                        alignment: Alignment.topLeft,
                        children: [...previous, ?current],
                      ),
                      child: hasBody
                          ? ClampedContent(
                              key: const ValueKey('body'),
                              maxHeight: 236,
                              child: MarkdownText(m.body, fontSize: 13, caretColor: m.isStreaming ? ink : null),
                            )
                          : Padding(
                              key: ValueKey(m.isStreaming ? 'streaming-empty' : 'done-empty'),
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                m.isStreaming ? '正在执行步骤并整理结论，回复将平滑呈现在此…' : '本回合无正文回复，点击查看工作过程',
                                style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textTertiary),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      }
      final excerptText = excerpt(m.body, max: 140);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          header,
          ...process,
          if (excerptText.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.only(left: 8),
              decoration: BoxDecoration(border: Border(left: BorderSide(color: ink.withValues(alpha: 0.4), width: 2))),
              child: Text(
                excerptText,
                maxLines: widget.compact ? 3 : 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textSecondary),
              ),
            ),
          ],
          const SizedBox(height: 7),
          footer(hi),
        ],
      );
    }

    return AnimatedOpacity(
      duration: Motion.medium,
      opacity: widget.dimmed ? 0.36 : 1,
      child: Pressable(
        onTap: () => openTurnDetail(context, room: widget.room, message: widget.message),
        pressScale: 0.99,
        tooltip: '查看 ${app.nameOf(m.authorId)} 的完整工作过程',
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.medium,
          curve: Motion.emphasized,
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 9),
          decoration: BoxDecoration(
            color: hi ? Color.alphaBlend(c.hover, card) : card,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: live ? ink.withValues(alpha: 0.55) : (hi ? c.textTertiary.withValues(alpha: 0.35) : c.paneBorder)),
            boxShadow: hi || live
                ? [BoxShadow(color: (live ? ink : c.shadow).withValues(alpha: live ? 0.18 : 0.25), blurRadius: 18, offset: const Offset(0, 5))]
                : null,
          ),
          child: AnimatedSize(
            duration: VisualPrefs.reduced(context) ? Duration.zero : Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topLeft,
            clipBehavior: Clip.none,
            child: body(hi),
          ),
        ),
      ),
    );
  }
}

class _RecentRow extends StatelessWidget {
  const _RecentRow({required this.p, required this.step, required this.ink});
  final TurnProcess p;
  final ProcessStep step;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final s = step;
    final command = s.group == 'tools' && (s.attributes['toolKind'] == 'execute' || s.attributes['command'] is String);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          StepStatusIcon(status: s.status, ink: ink, size: 12),
          const SizedBox(width: 6),
          Icon(stepIcon(s), size: 12.5, color: c.textTertiary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              stepHeadline(p, s),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: command || s.group == 'changes'
                  ? monoStyle(context, size: 11, color: c.textSecondary)
                  : TextStyle(fontSize: 11.5, color: s.status == StepStatus.waiting ? c.warning : c.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _LegacyRow extends StatelessWidget {
  const _LegacyRow({required this.call, required this.ink});
  final ToolCall call;
  final Color ink;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final status = switch (call.status) {
      ToolStatus.running => StepStatus.running,
      ToolStatus.pending => StepStatus.waiting,
      ToolStatus.failed => StepStatus.failed,
      _ => StepStatus.done,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          StepStatusIcon(status: status, ink: ink, size: 12),
          const SizedBox(width: 6),
          Expanded(
            child: Text(call.detail ?? call.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11, color: c.textSecondary)),
          ),
        ],
      ),
    );
  }
}

class _MiniStatus extends StatelessWidget {
  const _MiniStatus({required this.label, required this.color, required this.live});
  final String label;
  final Color color;
  final bool live;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(6, 2, 7, 2),
        decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(8)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (live)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: SizedBox(width: 8, height: 8, child: CircularProgressIndicator(strokeWidth: 1.3, color: color)),
              ),
            Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: color)),
          ],
        ),
      );
}

class _Pill extends StatelessWidget {
  const _Pill({this.icon, this.leading, required this.text, this.accent = false, this.highlighted = false});
  final IconData? icon;
  final Widget? leading;
  final String text;
  final bool accent;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final tone = accent ? c.accent : c.textSecondary;
    return AnimatedContainer(
      duration: Motion.fast,
      padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
      decoration: BoxDecoration(
        color: highlighted ? Color.alphaBlend(c.hover, c.paneSolid) : c.paneSolid,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent ? c.accent.withValues(alpha: 0.4) : c.paneBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: 8)],
          if (icon != null) ...[Icon(icon, size: 15, color: tone), const SizedBox(width: 6)],
          Flexible(
            child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: tone)),
          ),
        ],
      ),
    );
  }
}

class _Avatars extends StatelessWidget {
  const _Avatars({required this.ids});
  final List<String> ids;

  @override
  Widget build(BuildContext context) {
    final shown = ids.take(4).toList();
    if (shown.isEmpty) return const SizedBox.shrink();
    const size = 20.0, step = 13.0;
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
