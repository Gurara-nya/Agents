import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../context/approval_card.dart';
import '../context/plan_card.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/question_card.dart';
import '../widgets/user_action_card.dart';
import 'memory_sheet.dart';
import 'sheet.dart';

/// F9 / B29：全局统一注意力收件箱（Ctrl+Shift+A）：
/// 聚合跨圆桌待审批、待回答模型提问、待批准执行计划、记忆修订提案、完成审阅与失败/阻塞事项；
/// 支持全键盘 `J/K` 选择、`A` 允许、`D` 拒绝、`Enter` 跳转定位、`Esc` 关闭。
Future<void> showAttentionSheet(BuildContext context) => showAdaptiveSheet<void>(
      context,
      maxWidth: 740,
      builder: (_) => const _AttentionBody(),
    );

class _AttentionBody extends StatefulWidget {
  const _AttentionBody();

  @override
  State<_AttentionBody> createState() => _AttentionBodyState();
}

class _AttentionBodyState extends State<_AttentionBody> {
  final _focus = FocusNode();
  int _selected = 0;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focus.requestFocus();
      final app = AppScope.read(context);
      if (app.capabilities.attention || app.isDemo) {
        unawaited(_refresh(app));
      }
    });
  }

  Future<void> _refresh(AppController app) async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await app.refreshAttention();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  List<_InboxItem> _items(AppController app) {
    final out = <_InboxItem>[];
    final seenApprovalIds = <String>{};
    final seenQuestionIds = <String>{};
    final seenPlanIds = <String>{};
    final seenProposalIds = <String>{};
    final seenMessageIds = <String>{};

    for (final a in app.pendingApprovals.value) {
      seenApprovalIds.add(a.id);
      out.add(_InboxItem(kind: _InboxKind.approval, roomId: a.roomId, approval: a));
    }
    for (final q in app.pendingQuestions.value) {
      seenQuestionIds.add(q.id);
      out.add(_InboxItem(kind: _InboxKind.question, roomId: q.roomId, question: q));
    }
    final rc = app.roomController;
    if (rc != null) {
      for (final p in rc.pendingPlans) {
        seenPlanIds.add(p.id);
        out.add(_InboxItem(kind: _InboxKind.plan, roomId: p.roomId, plan: p));
      }
      for (final mp in rc.pendingMemoryProposals) {
        seenProposalIds.add(mp.id);
        out.add(_InboxItem(kind: _InboxKind.memoryProposal, roomId: mp.roomId, proposal: mp));
      }
    }
    final serverFeed = app.serverAttention.value;
    if (serverFeed != null) {
      for (final item in serverFeed.items) {
        if (item.approvalId != null && seenApprovalIds.contains(item.approvalId)) continue;
        if (item.questionId != null && seenQuestionIds.contains(item.questionId)) continue;
        if (item.kind == 'plan' && item.sourceId != null && seenPlanIds.contains(item.sourceId)) continue;
        if ((item.kind == 'memoryProposal' || item.source == 'memoryProposal') &&
            item.sourceId != null &&
            seenProposalIds.contains(item.sourceId)) {
          continue;
        }
        if (item.messageId != null) seenMessageIds.add(item.messageId!);
        out.add(_InboxItem(kind: _InboxKind.serverItem, roomId: item.roomId, serverItem: item));
      }
    }
    if (rc != null) {
      for (final m in rc.attentionMessages) {
        if (seenMessageIds.contains(m.id)) continue;
        out.add(_InboxItem(kind: _InboxKind.message, roomId: m.roomId, message: m));
      }
    }
    return out;
  }

  void _jumpToItem(AppController app, _InboxItem item) {
    final nav = Navigator.of(context);
    final rootCtx = nav.context;
    nav.maybePop();
    if (item.roomId.isNotEmpty && app.roomId != item.roomId) {
      app.selectRoom(item.roomId, syncProject: true);
    }
    if (item.approval != null || item.plan != null) {
      app.showContext(ContextTab.approvals);
    } else if (item.proposal != null) {
      final rc = app.roomController;
      if (rc != null && rootCtx.mounted) unawaited(showRoomMemorySheet(rootCtx, rc));
    } else if (item.message != null) {
      unawaited(app.roomController?.jumpTo(item.message!.id));
    } else if (item.serverItem != null) {
      final s = item.serverItem!;
      if (s.runId != null && s.runId!.isNotEmpty) {
        app.openOrchestratorConsole(targetRoomId: s.roomId, runId: s.runId);
      } else if (s.kind == 'review') {
        app.showContext(ContextTab.artifacts);
      } else if (s.kind == 'plan' || s.kind == 'approval') {
        app.showContext(ContextTab.approvals);
      } else if (s.kind == 'memoryProposal' || s.source == 'memoryProposal') {
        final rc = app.roomController;
        if (rc != null && rootCtx.mounted) unawaited(showRoomMemorySheet(rootCtx, rc));
      } else if (s.messageId != null) {
        unawaited(app.roomController?.jumpTo(s.messageId!));
      }
    }
  }

  void _runInboxAction(Future<Object?> Function() action) {
    unawaited(action().catchError((Object e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
      return null;
    }));
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e, AppController app, List<_InboxItem> items) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final focused = FocusManager.instance.primaryFocus;
    final inEditable = focused != null && focused != _focus && focused.context?.widget is EditableText;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    if (inEditable || items.isEmpty) return KeyEventResult.ignored;
    final idx = _selected.clamp(0, items.length - 1);
    if (k == LogicalKeyboardKey.keyJ || k == LogicalKeyboardKey.arrowDown) {
      setState(() => _selected = (idx + 1) % items.length);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.keyK || k == LogicalKeyboardKey.arrowUp) {
      setState(() => _selected = (idx - 1 + items.length) % items.length);
      return KeyEventResult.handled;
    }
    final cur = items[idx];
    if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
      _jumpToItem(app, cur);
      return KeyEventResult.handled;
    }
    if (cur.approval != null) {
      if (k == LogicalKeyboardKey.keyA) {
        final allow = cur.approval!.options.where((o) => o.kind == PermissionKind.allowOnce).firstOrNull;
        if (allow != null) _runInboxAction(() => app.resolveApproval(cur.approval!, allow.id));
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.keyD) {
        final reject = cur.approval!.options.where((o) => !o.kind.isAllow).firstOrNull;
        if (reject != null) _runInboxAction(() => app.resolveApproval(cur.approval!, reject.id));
        return KeyEventResult.handled;
      }
    } else if (cur.plan != null) {
      if (k == LogicalKeyboardKey.keyA) {
        _runInboxAction(() => app.resolvePlan(cur.plan!.id, decision: 'approve', expectedVersion: cur.plan!.revision));
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.keyD) {
        _runInboxAction(() => app.resolvePlan(cur.plan!.id, decision: 'reject', expectedVersion: cur.plan!.revision));
        return KeyEventResult.handled;
      }
    } else if (cur.proposal != null) {
      if (k == LogicalKeyboardKey.keyA) {
        _runInboxAction(() => app.resolveMemoryProposal(cur.proposal!.roomId, cur.proposal!.id, decision: 'approve'));
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.keyD) {
        _runInboxAction(() => app.resolveMemoryProposal(cur.proposal!.roomId, cur.proposal!.id, decision: 'reject'));
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;

    return ListenableBuilder(
      listenable: Listenable.merge([
        app.pendingApprovals,
        app.pendingQuestions,
        app.serverAttention,
        app.collabTick,
        ?app.roomController,
      ]),
      builder: (context, _) {
        final items = _items(app);
        final approvals = [for (final x in items) if (x.approval != null) x];
        final questions = [for (final x in items) if (x.question != null) x];
        final plans = [for (final x in items) if (x.plan != null) x];
        final proposals = [for (final x in items) if (x.proposal != null) x];
        final serverItems = [for (final x in items) if (x.serverItem != null) x];
        final msgs = [for (final x in items) if (x.message != null) x];
        final selIdx = items.isEmpty ? -1 : _selected.clamp(0, items.length - 1);

        int indexOfItem(_InboxItem item) => items.indexOf(item);

        return Focus(
          focusNode: _focus,
          onKeyEvent: (n, e) => _onKey(n, e, app, items),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 650),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
                  child: Row(
                    children: [
                      Icon(Icons.notifications_active_outlined, size: 20, color: c.warning),
                      const SizedBox(width: 10),
                      Text('待你处理', style: context.textStyles.titleMedium),
                      const SizedBox(width: 10),
                      if (items.isNotEmpty) Tag('${items.length} 项待处理', color: c.warning, filled: true),
                      if (app.serverAttention.value != null) ...[
                        const SizedBox(width: 6),
                        Tag('全主机聚合', color: c.info),
                      ],
                      const Spacer(),
                      if (app.capabilities.attention || app.isDemo)
                        IconAction(
                          icon: Icons.refresh_rounded,
                          tooltip: '刷新收件箱',
                          onTap: _refreshing ? null : () => _refresh(app),
                        ),
                      IconAction(
                        icon: Icons.close_rounded,
                        tooltip: '关闭（Esc）',
                        onTap: () => Navigator.of(context).maybePop(),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: c.divider),
                Flexible(
                  child: items.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 20),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.check_circle_outline_rounded, size: 36, color: c.success),
                              const SizedBox(height: 10),
                              Text('所有圆桌都已清零，暂无需要你处理的事项', style: TextStyle(fontSize: 13.5, color: c.textSecondary)),
                            ],
                          ),
                        )
                      : SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (approvals.isNotEmpty) ...[
                                SectionLabel('待审批（${approvals.length}）'),
                                BatchApprovalBar(approvals: [for (final x in approvals) x.approval!]),
                                for (final x in approvals)
                                  _SelectableWrapper(
                                    key: ValueKey('a:${x.approval!.id}'),
                                    selected: selIdx == indexOfItem(x),
                                    onTap: () => setState(() => _selected = indexOfItem(x)),
                                    child: ApprovalCard(key: ValueKey(x.approval!.id), approval: x.approval!, dense: true),
                                  ),
                                const SizedBox(height: 12),
                              ],
                              if (questions.isNotEmpty) ...[
                                SectionLabel('待回答提问（${questions.length}）'),
                                for (final x in questions)
                                  _SelectableWrapper(
                                    key: ValueKey('q:${x.question!.id}'),
                                    selected: selIdx == indexOfItem(x),
                                    onTap: () => setState(() => _selected = indexOfItem(x)),
                                    child: QuestionCard(key: ValueKey(x.question!.id), question: x.question!, dense: true),
                                  ),
                                const SizedBox(height: 12),
                              ],
                              if (plans.isNotEmpty) ...[
                                SectionLabel('待批准计划（${plans.length}）'),
                                for (final x in plans)
                                  _SelectableWrapper(
                                    key: ValueKey('p:${x.plan!.id}'),
                                    selected: selIdx == indexOfItem(x),
                                    onTap: () => setState(() => _selected = indexOfItem(x)),
                                    child: PlanCard(key: ValueKey(x.plan!.id), plan: x.plan!, dense: true),
                                  ),
                                const SizedBox(height: 12),
                              ],
                              if (proposals.isNotEmpty) ...[
                                SectionLabel('记忆修订提案（${proposals.length}）'),
                                for (final x in proposals)
                                  _SelectableWrapper(
                                    key: ValueKey('m:${x.proposal!.id}'),
                                    selected: selIdx == indexOfItem(x),
                                    onTap: () => setState(() => _selected = indexOfItem(x)),
                                    child: _MemoryProposalInboxCard(key: ValueKey(x.proposal!.id), proposal: x.proposal!),
                                  ),
                                const SizedBox(height: 12),
                              ],
                              if (serverItems.isNotEmpty) ...[
                                SectionLabel('审阅、告警与跨桌待办（${serverItems.length}）'),
                                for (final x in serverItems)
                                  _SelectableWrapper(
                                    key: ValueKey('s:${x.serverItem!.id}'),
                                    selected: selIdx == indexOfItem(x),
                                    onTap: () => _jumpToItem(app, x),
                                    child: _ServerAttentionRow(
                                      item: x.serverItem!,
                                      onAck: x.serverItem!.requiresDecision
                                          ? null
                                          : () => _runInboxAction(() => app.ackAttention(x.serverItem!.roomId, x.serverItem!.id)),
                                    ),
                                  ),
                                const SizedBox(height: 12),
                              ],
                              if (msgs.isNotEmpty) ...[
                                SectionLabel('失败 / 待核对消息（${msgs.length}）'),
                                for (final x in msgs)
                                  _SelectableWrapper(
                                    selected: selIdx == indexOfItem(x),
                                    onTap: () => _jumpToItem(app, x),
                                    child: _AttentionMessageRow(message: x.message!),
                                  ),
                              ],
                            ],
                          ),
                        ),
                ),
                Divider(height: 1, color: c.divider),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                  child: Text(
                    '快捷键：J / K 上下选择 · A 批准 / 允许 · D 拒绝 · Enter 跳转定位 · Esc 关闭',
                    style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

enum _InboxKind { approval, question, plan, memoryProposal, serverItem, message }

class _InboxItem {
  const _InboxItem({
    required this.kind,
    required this.roomId,
    this.approval,
    this.question,
    this.plan,
    this.proposal,
    this.serverItem,
    this.message,
  });
  final _InboxKind kind;
  final String roomId;
  final ApprovalRequest? approval;
  final QuestionRequest? question;
  final WorkPlan? plan;
  final MemoryProposal? proposal;
  final AttentionItem? serverItem;
  final Message? message;
}

class _SelectableWrapper extends StatelessWidget {
  const _SelectableWrapper({super.key, required this.selected, required this.onTap, required this.child});
  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: Motion.fast,
        margin: const EdgeInsets.only(bottom: 8),
        padding: EdgeInsets.all(selected ? 2 : 0),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: selected ? c.accent : Colors.transparent, width: 1.5),
        ),
        child: child,
      ),
    );
  }
}

class _MemoryProposalInboxCard extends StatefulWidget {
  const _MemoryProposalInboxCard({super.key, required this.proposal});
  final MemoryProposal proposal;

  @override
  State<_MemoryProposalInboxCard> createState() => _MemoryProposalInboxCardState();
}

class _MemoryProposalInboxCardState extends State<_MemoryProposalInboxCard> {
  bool _busy = false;

  Future<void> _decide(AppController app, String decision) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await app.resolveMemoryProposal(widget.proposal.roomId, widget.proposal.id, decision: decision);
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('处理记忆提案失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final p = widget.proposal;
    return UserActionCard(
      dense: true,
      tone: UserActionTone.info,
      leading: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(color: c.info.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(8)),
        child: Icon(Icons.auto_stories_outlined, size: 15, color: c.info),
      ),
      title: p.title,
      badgeLabel: '记忆提案',
      badgeIcon: Icons.auto_stories_outlined,
      body: (p.summary.isEmpty && p.diff.isEmpty)
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (p.summary.isNotEmpty) Text(p.summary, style: TextStyle(fontSize: 12, color: c.textSecondary)),
                if (p.diff.isNotEmpty) ...[
                  if (p.summary.isNotEmpty) const SizedBox(height: 6),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(color: c.codeBg, borderRadius: BorderRadius.circular(8)),
                    child: Text(p.diff, maxLines: 5, overflow: TextOverflow.ellipsis, style: monoStyle(context, size: 11)),
                  ),
                ],
              ],
            ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          UserActionButton(
            label: '拒绝',
            kind: UserActionButtonKind.danger,
            disabled: _busy,
            onTap: () => _decide(app, 'reject'),
          ),
          const SizedBox(width: 8),
          UserActionButton(
            label: '批准写入记忆',
            kind: UserActionButtonKind.primary,
            icon: Icons.check_rounded,
            busy: _busy,
            disabled: _busy,
            onTap: () => _decide(app, 'approve'),
          ),
        ],
      ),
    );
  }
}

class _ServerAttentionRow extends StatelessWidget {
  const _ServerAttentionRow({required this.item, this.onAck});
  final AttentionItem item;
  final VoidCallback? onAck;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final (String label, UserActionTone tone, IconData icon) = switch (item.kind) {
      'orchestrator' => ('指挥者待办', item.blocking ? UserActionTone.warning : UserActionTone.accent, Icons.hub_outlined),
      'manual_reply' => ('待你转交', UserActionTone.warning, Icons.content_paste_go_rounded),
      'review' => ('审阅完成', UserActionTone.success, Icons.rate_review_outlined),
      'plan' => ('待审计划', UserActionTone.accent, Icons.playlist_add_check_rounded),
      'memoryProposal' => ('记忆提案', UserActionTone.info, Icons.auto_stories_outlined),
      'blocker' => ('阻塞', UserActionTone.danger, Icons.block_rounded),
      'uncertain' => ('待核对', UserActionTone.warning, Icons.help_outline_rounded),
      _ => ('待处理', UserActionTone.warning, Icons.notification_important_outlined),
    };
    final tint = UserActionCard.toneColor(c, tone);
    final roomName = app.roomById(item.roomId)?.name ?? item.roomId;
    final sub = [
      roomName,
      if (item.createdAt != null) relativeLabel(item.createdAt!),
    ].join(' · ');
    return UserActionCard(
      dense: true,
      tone: tone,
      leading: item.kind == 'orchestrator' || (item.kind == 'manual_reply' && item.memberId != null)
          ? MemberAvatar(
              memberId: item.kind == 'orchestrator' ? orchestratorId : item.memberId!,
              size: 28,
              ring: item.blocking || item.kind == 'manual_reply',
            )
          : Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(color: tint.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(8)),
              child: Icon(icon, size: 15, color: tint),
            ),
      title: item.title,
      subtitle: sub,
      badgeLabel: label,
      badgeIcon: icon,
      headerTrailing: onAck != null
          ? UserActionButton(
              label: '已知晓',
              kind: UserActionButtonKind.subtle,
              onTap: onAck,
            )
          : Icon(Icons.arrow_forward_ios_rounded, size: 13, color: c.textTertiary),
    );
  }
}

class _AttentionMessageRow extends StatelessWidget {
  const _AttentionMessageRow({required this.message});
  final Message message;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final uncertain = message.state == MessageState.uncertain;
    final tint = uncertain ? c.warning : c.danger;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tint.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          MemberAvatar(memberId: message.authorId, size: 28, ring: false),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(app.nameOf(message.authorId), style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                    const SizedBox(width: 8),
                    Tag(uncertain ? '待核对' : '执行失败', color: tint, filled: true),
                    const Spacer(),
                    Text(relativeLabel(message.createdAt), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  message.body.trim().isEmpty ? '（空内容）' : message.body.replaceAll('\n', ' '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: c.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Icon(Icons.arrow_forward_ios_rounded, size: 13, color: c.textTertiary),
        ],
      ),
    );
  }
}
