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
import '../widgets/clamped.dart';
import '../widgets/common.dart';
import '../widgets/flow_graph.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';
import '../windows/app_windows.dart';
import 'round_block.dart' show excerpt;
import 'debate_labels.dart';
import 'round_causality.dart';
import 'round_scribe_card.dart';

/// 指挥轮次已向宿主请求过运行详情的记录（每个圆桌控制器各一份，避免重复请求）。
final _runRequests = Expando<Set<String>>('flowRunRequests');

/// 回合流程视图（与指挥台任务编排图同一套画布与连线风格）：
///
/// * 每一轮封装为一个独立的浅底边框画布，顶部展示轮次模式、统计与折叠控制；
/// * 连线表示“由谁引出”：接力 / 讨论接到被回复的成员消息，指挥运行按计划依赖逐轮串起来（含迭代），
///   而不是全部挂在你的发言下面（见 [RoundUpstream]）；同一层排成一行，下游落在上游正下方；
/// * 连线统一中性色，进行中的一条用强调色并带光晕（与指挥台一致）；交接 / 互评序号以小字贴在箭杆旁，不再压在线上；
/// * 你的发言是居中的发起节点（接力按单列卡宽，多人并行按参与人数展开）；成员回复是统一宽度的状态卡片，点卡看完整过程；
/// * 轻量书记员纪要独立置于每轮画布底部总结栏。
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
    final app = AppScope.read(context);
    final listen = <Listenable>[...round.items, ?round.root, app.scribe];
    return ListenableBuilder(
      listenable: Listenable.merge(listen),
      builder: (context, _) {
        final runId = _runIdOf(round);
        if (runId == null) return _build(context, null);
        // 指挥轮次：连线按运行计划的依赖画，运行详情到达或更新时需要重画。
        return ListenableBuilder(
          listenable: room,
          builder: (context, _) => _build(context, _runFor(runId)),
        );
      },
    );
  }

  /// 本轮所属的指挥运行（派单事件或成员消息的 meta.runId）。
  static String? _runIdOf(TimelineRound round) {
    for (final n in round.items) {
      final id = n.value.meta['runId'];
      if (id is String && id.isNotEmpty) return id;
    }
    return null;
  }

  /// 适合挂在发起节点下的事件：本轮起止 / 暂停 / 恢复等提示与指挥安排摘要；交接、指挥派单、调度笔记除外。
  static bool _isRoundCaption(Message e) {
    final type = e.meta['type'];
    if (type == 'handoff') return false;
    // 讨论的阶段切换由分层本身表达；结束由“交回给你”节点表达。
    if (type == 'debate.phase' || type == 'debate.done') return false;
    if (type == 'orchestrator.plan') return true;
    if (type is String && type.startsWith('orchestrator')) return false;
    return e.meta['runId'] == null;
  }

  OrchestratorRun? _runFor(String runId) {
    final run = room.runDetails[runId];
    if (run != null) return run;
    final requested = _runRequests[room] ??= <String>{};
    if (requested.add(runId)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(room.refreshRun(runId)));
    }
    return null;
  }

  Widget _build(BuildContext context, OrchestratorRun? run) {
    final app = AppScope.read(context);
    final c = context.colors;
    final mode = round.mode;
    final replies = [
      for (final n in round.items)
        if (!n.value.isEvent && n.value.authorId != userId) n,
    ];
    final events = [for (final n in round.items) if (n.value.isEvent) n.value];
    final handoffs = [for (final e in events) if (e.meta['type'] == 'handoff') e];
    // 发起节点下只列本轮的起止 / 暂停等提示与指挥安排摘要；指挥派单、调度笔记属于各个回合，不堆在你的发言下面。
    final captions = [
      if (room.showEvents.value)
        for (final e in events)
          if (_isRoundCaption(e)) e.body,
    ].take(3).toList();
    final filter = room.authorFilter.value;

    final nodes = <Widget>[];
    final edges = <FlowEdge>[];
    final root = round.root;
    final scribeNotes = room.scribeMinutesForRound(round);
    final isLatestRound = room.rounds.isNotEmpty && room.rounds.last.id == round.id;
    final scribeLive = isLatestRound && app.scribe.value.status == ScribeStatus.summarizing;
    final hasScribe = root != null && (scribeNotes.isNotEmpty || scribeLive);
    final spanMs = round.last.difference(round.start).inMilliseconds;
    final roundLive = replies.any((n) => n.value.isStreaming);
    final toNames = root == null
        ? const <String>[]
        : [for (final id in root.value.to) if (id != userId) app.nameOf(id)];

    // 每条回复由谁引出：接力 / 讨论看 replyToId，指挥运行看计划依赖，其余按时间推断（见 RoundUpstream）。
    final upstream = RoundUpstream.resolve(
      replies: [for (final n in replies) n.value],
      events: events,
      rootId: root?.value.id,
      run: run,
      canonical: room.effectiveMessageId,
    );
    final rootChildren = upstream.links.values.where((ls) => ls.any((l) => l.parent == RoundUpstream.root)).length;
    final debating = events.any((e) => e.meta['protocol'] == 'debate' || DebatePhaseEvent.of(e.meta) != null);

    // 1. 独立的发起节点：接力 / 单人时与卡片同宽（整列对齐），多人并行时按参与人数展开（最多 wideWidth）。
    //    收件人为空表示面向全群，按圆桌成员数预留宽度，避免第一条回复到达时发起节点突然变宽；
    //    指挥运行由指挥者逐个派单，按实际直接接在你发言下面的回复数展开。
    final recipients = toNames.isNotEmpty ? toNames.length : (app.roomById(room.roomId)?.memberIds.length ?? 1);
    // 讨论协议：只有参与者并行立论（主持人不在第一层）。
    final fanWidth = mode == SendMode.relay
        ? 1
        : debating
            ? (toNames.isNotEmpty ? toNames.length : (rootChildren < 1 ? 1 : rootChildren))
        : (mode == SendMode.orchestrate || run != null)
            ? (rootChildren < 1 ? 1 : rootChildren)
            : [recipients, round.authors.where((id) => id != userId).length].fold(1, (a, b) => a > b ? a : b);
    nodes.add(FlowNode(
      id: 'root',
      level: 0,
      shape: root == null ? FlowNodeShape.pill : FlowNodeShape.wide,
      span: fanWidth,
      child: root == null
          ? _Pill(icon: Icons.notes_rounded, text: captions.isEmpty ? '成员发言' : captions.first)
          : KeyedSubtree(
              key: keyFor(root.value.id),
              child: _RootNode(
                message: root,
                round: round,
                captions: captions,
              ),
            ),
    ));

    if (collapsed) {
      final authors = round.authors;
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
                : '${replies.length} 条回复${spanMs > 1500 ? ' · 历时 ${fmtMs(spanMs)}' : ''} · 展开',
          ),
        ),
      ));
      edges.add(const FlowEdge('root', 'summary'));
    } else {
      final level = <String, int>{};
      final byId = {for (final n in replies) n.value.id: n};
      final usedHandoffs = <String>{};
      var hop = 0;

      // 层级 = 所有上游里最深的一层 + 1（最长路径；乱序到达或异常回指时退回第 1 层，不会出现同层或回指连线）。
      int levelOf(String id, Set<String> visiting) {
        final known = level[id];
        if (known != null) return known;
        var lv = 1;
        if (visiting.add(id)) {
          for (final l in upstream.links[id] ?? const <UpstreamLink>[]) {
            if (l.parent == RoundUpstream.root || !byId.containsKey(l.parent)) continue;
            final pl = levelOf(l.parent, visiting) + 1;
            if (pl > lv) lv = pl;
          }
          visiting.remove(id);
        }
        return level[id] = lv;
      }

      String? handoffLabel(String parent, Message m) {
        hop++;
        final from = byId[parent]!.value.authorId;
        // 交接事件记录的可能是回合里用 send_message 发出、已并入回合卡片的消息。
        bool fromParent(Message e) {
          final id = e.meta['fromMessageId'];
          return id is String && room.effectiveMessageId(id) == parent;
        }

        final ev = handoffs
                .where((e) =>
                    !usedHandoffs.contains(e.id) &&
                    fromParent(e) &&
                    e.meta['toMessageId'] == m.id)
                .firstOrNull ??
            handoffs
                .where((e) =>
                    !usedHandoffs.contains(e.id) &&
                    ((e.meta['toMessageId'] == m.id) ||
                        (fromParent(e) && e.meta['to'] == m.authorId)))
                .firstOrNull ??
            handoffs
                .where((e) => !usedHandoffs.contains(e.id) && e.meta['from'] == from && e.meta['to'] == m.authorId)
                .firstOrNull;
        if (ev != null) usedHandoffs.add(ev.id);
        // 指挥运行里成员互发消息不算接力交接，不编号。
        if (ev == null && mode != SendMode.relay && mode != SendMode.discuss) return null;
        final numHop = ev?.meta['n'] ?? hop;
        final limit = ev?.meta['limit'];
        return mode == SendMode.discuss ? '互评 $numHop' : '交接 $numHop${limit == null ? '' : '/$limit'}';
      }

      for (final n in replies) {
        final m = n.value;
        levelOf(m.id, <String>{});
        final links = upstream.links[m.id] ?? const [UpstreamLink(RoundUpstream.root, UpstreamKind.root)];
        for (final l in links) {
          final parent = byId.containsKey(l.parent) ? l.parent : 'root';
          final label = switch (l.kind) {
            UpstreamKind.reply when parent != 'root' => handoffLabel(parent, m),
            UpstreamKind.iteration => '第 ${l.iteration} 轮迭代',
            UpstreamKind.challenge || UpstreamKind.answer => l.note,
            _ => null,
          };
          // 与指挥台一致：连线统一中性色，只有进行中的一条用强调色。
          edges.add(FlowEdge(
            parent,
            m.id,
            label: label,
            color: m.isStreaming ? c.accent : null,
            live: m.isStreaming,
          ));
        }
        final task = upstream.tasks[m.id];
        final stamp = DebateStamp.of(m.meta);
        nodes.add(FlowNode(
          id: m.id,
          level: level[m.id]!,
          child: KeyedSubtree(
            key: keyFor(m.id),
            child: FlowCard(
              room: room,
              message: n,
              dimmed: filter.isNotEmpty && !filter.contains(m.authorId),
              compact: compact,
              caption: stamp != null
                  ? debateCaption(stamp)
                  : task == null
                      ? null
                      : '${task.title}${task.iteration > 1 ? ' · 第 ${task.iteration} 轮' : ''}',
              captionIcon: stamp != null ? debateIcon(stamp.phase) : null,
            ),
          ),
        ));
      }

      // 讨论结束：裁决（或各方最后一条发言）交回给你。
      final done = debating ? events.where((e) => DebatePhaseEvent.of(e.meta)?.isDone ?? false).lastOrNull : null;
      if (done != null) {
        final needsUser = done.meta['needsUser'] == true;
        final verdict = replies.where((n) => DebateStamp.of(n.value.meta)?.phase == DebatePhase.verdict).lastOrNull;
        final latest = <String, Message>{};
        for (final n in replies) {
          final s = DebateStamp.of(n.value.meta);
          if (s == null) continue;
          final prev = latest[n.value.authorId];
          final prevStamp = prev == null ? null : DebateStamp.of(prev.meta);
          if (prevStamp == null || RoundUpstream.debateOrder(s) >= RoundUpstream.debateOrder(prevStamp)) {
            latest[n.value.authorId] = n.value;
          }
        }
        final parents = verdict != null ? [verdict.value.id] : [for (final m in latest.values) m.id];
        if (parents.isNotEmpty) {
          final depth = parents.map((id) => level[id] ?? 1).fold(1, (a, b) => a > b ? a : b);
          nodes.add(FlowNode(
            id: 'end',
            level: depth + 1,
            shape: FlowNodeShape.pill,
            child: _Pill(
              icon: needsUser ? Icons.how_to_vote_outlined : Icons.gavel_rounded,
              text: needsUser ? '讨论结束 · 等你裁决' : '已裁决 · 等你审阅',
              accent: true,
            ),
          ));
          for (final p in parents) {
            edges.add(FlowEdge(p, 'end'));
          }
        }
      }

      // 接力 / 互评结束：交回给你。
      final last = replies.lastOrNull?.value;
      final back = handoffs.where((e) => e.meta['to'] == userId).lastOrNull;
      final relayed = mode == SendMode.relay || mode == SendMode.discuss;
      if (!debating &&
          last != null &&
          !last.isStreaming &&
          (back != null || (relayed && last.to.contains(userId)))) {
        final n = back?.meta['n'], limit = back?.meta['limit'];
        nodes.add(FlowNode(
          id: 'end',
          level: (level[last.id] ?? 1) + 1,
          shape: FlowNodeShape.pill,
          child: const _Pill(icon: Icons.assignment_return_outlined, text: '交回给你 · 等你审阅', accent: true),
        ));
        edges.add(FlowEdge(
          last.id,
          'end',
          label: n == null ? null : '交接 $n${limit == null ? '' : '/$limit'}',
        ));
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Container(
        decoration: BoxDecoration(
          color: c.codeBg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: roundLive ? c.accent.withValues(alpha: 0.45) : c.paneBorder,
            width: roundLive ? 1.2 : 1,
          ),
        ),
        padding: EdgeInsets.fromLTRB(compact ? 10 : 14, 10, compact ? 10 : 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 指挥台风格的本轮画布顶栏
            Row(
              children: [
                Icon(
                  Icons.account_tree_outlined,
                  size: 14,
                  color: roundLive ? c.accent : c.textTertiary,
                ),
                const SizedBox(width: 6),
                if (mode != null) ...[
                  _StateBadge(label: mode.label, color: c.accent),
                  const SizedBox(width: 6),
                ],
                Text(
                  clockLabel(round.start),
                  style: monoStyle(context, size: 11, color: c.textTertiary),
                ),
                if (toNames.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      mode == SendMode.relay ? toNames.join(' → ') : '→ ${toNames.join('、')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textSecondary),
                    ),
                  ),
                ],
                const Spacer(),
                if (replies.isNotEmpty)
                  Text(
                    '${replies.length} 步${spanMs > 1500 ? ' · ${fmtMs(spanMs)}' : ''}',
                    style: monoStyle(context, size: 10.5, color: c.textTertiary),
                  ),
                if (!compact && !collapsed && replies.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  Text(
                    '点选节点看完整过程',
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ],
                if (round.items.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  IconAction(
                    icon: collapsed ? Icons.unfold_more_rounded : Icons.unfold_less_rounded,
                    size: 26,
                    iconSize: 15,
                    tooltip: collapsed ? '展开本轮' : '收起本轮',
                    onTap: () => room.setRoundCollapsed(round.id, !collapsed),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 10),
            // 与指挥台任务编排图同一套参数：中性连线、统一卡宽、层间 S 形曲线；放不下时整体收窄，仍放不下再横向滚动。
            FlowGraph(
              edges: edges,
              edgeColor: c.textTertiary.withValues(alpha: 0.85),
              labelStyle: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w500,
                color: c.textSecondary,
                fontFamily: AppFonts.family,
                fontFamilyFallback: AppFonts.fallback,
              ),
              labelBackground: c.codeBg,
              packed: false,
              nodeWidth: compact ? 340 : 276,
              minNodeWidth: compact ? 176 : 184,
              wideWidth: compact ? 340 : 560,
              hGap: compact ? 12 : 20,
              vGap: compact ? 40 : 44,
              children: nodes,
            ),
            if (hasScribe) ...[
              const SizedBox(height: 12),
              Divider(height: 1, color: c.divider),
              const SizedBox(height: 10),
              RoundScribeCard(
                room: room,
                entries: scribeNotes,
                isLatestRound: isLatestRound,
                compact: true,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 你的发言：指挥台风格居中发起节点（独立于书记员栏，确保出边端口居中对称）。
class _RootNode extends StatelessWidget {
  const _RootNode({
    required this.message,
    required this.round,
    required this.captions,
  });

  final ValueNotifier<Message> message;
  final TimelineRound round;
  final List<String> captions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = message.value;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: Color.alphaBlend(c.accent.withValues(alpha: c.isDark ? 0.14 : 0.08), c.cardHigh),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.accent.withValues(alpha: c.isDark ? 0.42 : 0.32), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const MemberAvatar(memberId: userId, size: 22, ring: false),
              const SizedBox(width: 7),
              Text('你发起的回合', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text)),
              const Spacer(),
              Text(clockLabel(m.createdAt), style: monoStyle(context, size: 10.5, color: c.textTertiary)),
            ],
          ),
          const SizedBox(height: 6),
          ClampedContent(
            maxHeight: 108,
            enabled: true,
            child: MarkdownText(m.body, fontSize: 13),
          ),
          for (final t in captions)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Row(
                children: [
                  Icon(Icons.subdirectory_arrow_right_rounded, size: 13, color: c.textTertiary),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      t,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 成员回复节点卡（对齐指挥台 `_DagTaskCard` 紧凑视觉：统一 ~276px 宽，状态色描边、状态徽章、最近步骤/摘要，点击看完整过程与回复）。
class FlowCard extends StatefulWidget {
  const FlowCard({
    super.key,
    required this.room,
    required this.message,
    this.dimmed = false,
    this.compact = false,
    this.wide = false,
    this.caption,
    this.captionIcon,
  });
  final RoomController room;
  final ValueNotifier<Message> message;
  final bool dimmed;
  final bool compact;

  /// 指挥运行里对应的任务（标题 · 迭代），或讨论里的阶段与置信度，显示在状态徽章旁。
  final String? caption;
  final IconData? captionIcon;

  /// 保留兼容参数（0.5.1 起默认统一为指挥台风紧凑节点卡）。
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
    if (!identical(oldWidget.room, widget.room)) {
      _key = null;
      _p = null;
    }
    _bind();
  }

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
    final companions = widget.room.companionPostsOf(widget.message.value.id);
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: Listenable.merge([widget.message, ...companions, ?_p]),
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
      if (elapsed != null) fmtMs(elapsed),
      if (tools > 0) '$tools 工具',
      if (changed > 0) '$changed 文件',
    ];
    final excerptText = excerpt(widget.room.effectiveBodyOf(m), max: 120);
    final effectiveArtifacts = widget.room.effectiveArtifactIdsOf(m);
    final recent = p?.recent(excerptText.isEmpty || live ? 3 : 2) ?? const <ProcessStep>[];
    final to = m.to.where((id) => id.isNotEmpty).toList();
    final flowBadges = turnFlowBadges(context, widget.room, m, p);
    final borderTint = live ? const Color(0xFF3BE6C4) : tone;

    return AnimatedOpacity(
      duration: Motion.medium,
      opacity: widget.dimmed ? 0.36 : 1,
      child: Pressable(
        onTap: () => openTurnDetail(context, room: widget.room, message: widget.message),
        pressScale: 0.985,
        tooltip: '查看 ${app.nameOf(m.authorId)} 的完整工作过程与回复',
        builder: (context, hi, _) => AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: hi ? Color.alphaBlend(c.hover, c.cardHigh) : c.cardHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: hi
                  ? c.accent
                  : borderTint.withValues(alpha: live ? 0.85 : 0.45),
              width: live || hi ? 1.5 : 1.0,
            ),
            boxShadow: live || hi
                ? [
                    BoxShadow(
                      color: (live ? borderTint : c.shadow).withValues(alpha: live ? 0.18 : 0.16),
                      blurRadius: 14,
                      offset: const Offset(0, 4),
                    ),
                  ]
                : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              // 顶部：头像 + 成员名 + 收件人 + 停止按钮
              Row(
                children: [
                  MemberAvatar(
                    memberId: m.authorId,
                    name: app.nameOf(m.authorId),
                    size: 22,
                    status: live ? MemberStatus.streaming : null,
                    ring: live,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      app.nameOf(m.authorId),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.text),
                    ),
                  ),
                  if (to.isNotEmpty) ...[
                    const SizedBox(width: 4),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 92),
                      child: Text(
                        '→ ${to.map(app.nameOf).join('、')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: c.textTertiary),
                      ),
                    ),
                  ],
                  if (live) ...[
                    const SizedBox(width: 4),
                    StopTurnButton(
                      memberId: m.authorId,
                      roomId: widget.room.roomId,
                      turnKey: m.processRef?.turnKey,
                      compact: true,
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              // 状态胶囊 + 精简统计
              Wrap(
                spacing: 5,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _StateBadge(label: status, color: tone, live: live),
                  if (widget.caption != null)
                    Tag(widget.caption!, color: c.textSecondary, icon: widget.captionIcon ?? Icons.assignment_outlined),
                  for (final (label, tint, icon) in flowBadges.take(widget.caption == null ? 2 : 1)) Tag(label, color: tint, icon: icon),
                  if (metrics.isNotEmpty)
                    Text(
                      metrics.join(' · '),
                      style: monoStyle(context, size: 10, color: c.textTertiary),
                    ),
                ],
              ),
              // 最近过程步骤（精简 2–3 步）
              if (recent.isNotEmpty || (p == null && m.toolCalls.isNotEmpty)) ...[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.fromLTRB(7, 5, 6, 5),
                  decoration: BoxDecoration(
                    color: c.codeBg,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (p != null)
                        for (final s in recent) _RecentRow(p: p, step: s, ink: ink)
                      else
                        for (final t in m.toolCalls.reversed.take(3).toList().reversed) _LegacyRow(call: t, ink: ink),
                    ],
                  ),
                ),
              ] else if (p != null && !p.stepsLoaded && p.summary == null) ...[
                const SizedBox(height: 6),
                TypingDots(color: c.textTertiary, size: 4),
              ],
              // 紧凑回复摘要（2 行）
              if (excerptText.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  excerptText,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, height: 1.4, color: c.textSecondary),
                ),
              ],
              const SizedBox(height: 6),
              // 底栏：时间 + 产物数 + 打开过程
              Row(
                children: [
                  Text(clockLabel(m.createdAt), style: monoStyle(context, size: 10, color: c.textTertiary)),
                  if (effectiveArtifacts.isNotEmpty) ...[
                    const SizedBox(width: 7),
                    Icon(Icons.difference_outlined, size: 11.5, color: c.textTertiary),
                    Text(' ${effectiveArtifacts.length}', style: monoStyle(context, size: 10, color: c.textTertiary)),
                  ],
                  const Spacer(),
                  Text(
                    AppWindows.instance.supported ? '新窗口查看' : '完整过程',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: hi ? c.text : c.accent),
                  ),
                  Icon(
                    AppWindows.instance.supported ? Icons.open_in_new_rounded : Icons.chevron_right_rounded,
                    size: 13,
                    color: hi ? c.text : c.accent,
                  ),
                ],
              ),
            ],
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
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Row(
        children: [
          StepStatusIcon(status: s.status, ink: ink, size: 11.5),
          const SizedBox(width: 5),
          Icon(stepIcon(s), size: 12, color: c.textTertiary),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              stepHeadline(p, s),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: command || s.group == 'changes'
                  ? monoStyle(context, size: 10.5, color: c.textSecondary)
                  : TextStyle(fontSize: 11, color: s.status == StepStatus.waiting ? c.warning : c.textSecondary),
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
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Row(
        children: [
          StepStatusIcon(status: status, ink: ink, size: 11.5),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              call.detail ?? call.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: monoStyle(context, size: 10.5, color: c.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _StateBadge extends StatelessWidget {
  const _StateBadge({required this.label, required this.color, this.live = false});
  final String label;
  final Color color;
  final bool live;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (live) ...[
              SizedBox(width: 8, height: 8, child: CircularProgressIndicator(strokeWidth: 1.3, color: color)),
              const SizedBox(width: 4),
            ],
            Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: color)),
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
        color: highlighted ? Color.alphaBlend(c.hover, c.cardHigh) : c.cardHigh,
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: accent ? c.accent.withValues(alpha: 0.45) : c.paneBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: 8)],
          if (icon != null) ...[Icon(icon, size: 14, color: tone), const SizedBox(width: 6)],
          Flexible(
            child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: tone)),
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
    const size = 18.0, step = 12.0;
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
