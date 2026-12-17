import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/decor_ticker.dart';
import '../../core/file_links.dart';
import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../members/agent_page.dart';
import '../orchestrator/plan_card.dart';
import '../sheets/file_preview_sheet.dart';
import '../widgets/clamped.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';
import 'debate_labels.dart';
import 'manual_seat_panel.dart';
import 'message_actions.dart';
import 'member_call_views.dart';
import 'process_card.dart';
import '../process/turn_exchange.dart' show failureReason;
import 'turn_report.dart';
import '../widgets/toast.dart';
import '../widgets/fit_text.dart';
import '../widgets/orbit_loading.dart';
import '../windows/app_windows.dart';

/// 时间线上的一条：用户气泡、成员卡片或系统事件。
class MessageTile extends StatelessWidget {
  const MessageTile({
    super.key,
    required this.notifier,
    required this.room,
    required this.compact,
    this.metaTrailing,
    this.compactUserIndent = false,
  });

  final ValueNotifier<Message> notifier;
  final RoomController room;
  final bool compact;

  /// 附在你的发言元信息行末尾（轮次的折叠按钮）。
  final Widget? metaTrailing;

  /// 当右侧并排展示轻量书记员随行卡时，收窄用户气泡左侧留白以让出合理宽度。
  final bool compactUserIndent;

  @override
  Widget build(BuildContext context) {
    final companions = room.companionPostsOf(notifier.value.id);
    final listenable = companions.isEmpty ? notifier : Listenable.merge([notifier, ...companions]);
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: listenable,
        builder: (context, _) {
          final m = notifier.value;
          final Widget child = switch (m) {
            Message(isEvent: true) => _EventRow(message: m),
            Message(isUser: true) => _UserBubble(
                message: m,
                room: room,
                compact: compact,
                compactIndent: compactUserIndent,
                trailing: metaTrailing,
              ),
            _ => _AgentCard(notifier: notifier, room: room, compact: compact),
          };
          return _Highlight(room: room, id: m.id, child: child);
        },
      ),
    );
  }
}

/// 被引用跳转到时闪一下。
class _Highlight extends StatefulWidget {
  const _Highlight({required this.room, required this.id, required this.child});
  final RoomController room;
  final String id;
  final Widget child;

  @override
  State<_Highlight> createState() => _HighlightState();
}

class _HighlightState extends State<_Highlight> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void initState() {
    super.initState();
    widget.room.highlight.addListener(_onHighlight);
  }

  @override
  void didUpdateWidget(covariant _Highlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.room, widget.room)) {
      oldWidget.room.highlight.removeListener(_onHighlight);
      widget.room.highlight.addListener(_onHighlight);
    }
  }

  void _onHighlight() {
    if (widget.room.highlight.value == widget.id) {
      Future<void>.delayed(const Duration(milliseconds: 260), () {
        if (mounted) _c.forward(from: 0);
      });
    }
  }

  @override
  void dispose() {
    widget.room.highlight.removeListener(_onHighlight);
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) {
        final t = _c.value == 0 ? 0.0 : Curves.easeOut.transform(1 - (_c.value - 0.5).abs() * 2).clamp(0.0, 1.0);
        return DecoratedBox(
          decoration: BoxDecoration(
            color: c.accent.withValues(alpha: 0.14 * t),
            borderRadius: BorderRadius.circular(16),
          ),
          child: child,
        );
      },
      child: widget.child,
    );
  }
}

// ---------------------------------------------------------------------------
// 成员卡片
// ---------------------------------------------------------------------------

class _AgentCard extends StatefulWidget {
  const _AgentCard({required this.notifier, required this.room, required this.compact});

  final ValueNotifier<Message> notifier;
  Message get message => notifier.value;
  final RoomController room;
  final bool compact;

  @override
  State<_AgentCard> createState() => _AgentCardState();
}

final _cardRunRequests = Expando<Set<String>>('agentCardRunRequests');

class _AgentCardState extends State<_AgentCard> {
  bool _hover = false;

  void _openProcess() {
    openTurnDetail(context, room: widget.room, message: widget.notifier);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = widget.message;
    final effectiveBody = widget.room.effectiveBodyOf(m);
    final effectiveAttachments = widget.room.effectiveAttachmentIdsOf(m);
    final effectiveArtifacts = widget.room.effectiveArtifactIdsOf(m);
    final style = memberStyle(m.authorId, name: app.nameOf(m.authorId));
    final streaming = m.isStreaming;
    final avatarSize = widget.compact ? 26.0 : 28.0;

    final body = <Widget>[
      Padding(
        padding: EdgeInsets.only(right: widget.compact ? 0 : 64, top: 3),
        child: _Header(message: m, to: widget.room.effectiveRecipientsOf(m)),
      ),
      if (m.replyToId != null) ...[const SizedBox(height: 6), _Quote(room: widget.room, id: m.replyToId!)],
      if (m.processRef != null) ...[
        const SizedBox(height: 5),
        ProcessCard(room: widget.room, message: m),
      ] else ...[
        if (m.thoughts.isNotEmpty) ...[
          const SizedBox(height: 8),
          _Thoughts(text: m.thoughts, seconds: m.thinkingSeconds, live: streaming && effectiveBody.isEmpty, color: style.solid),
        ],
        if (m.toolCalls.isNotEmpty) ...[const SizedBox(height: 8), _ToolCalls(calls: m.toolCalls, color: style.solid)],
      ],
      if (effectiveBody.isNotEmpty) ...[
        const SizedBox(height: 6),
        AnimatedSize(
          duration: const Duration(milliseconds: 140),
          alignment: Alignment.topLeft,
          child: ClampedContent(
            enabled: !streaming && !widget.room.fresh.contains(m.id),
            child: SelectionArea(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                excludeFromSemantics: true,
                onTap: _openProcess,
                child: MarkdownText(effectiveBody, room: widget.room, memberId: m.authorId, turnKey: m.processRef?.turnKey, caretColor: streaming ? style.solid : null),
              ),
            ),
          ),
        ),
      ] else if (streaming && m.processRef == null && m.thoughts.isEmpty && m.toolCalls.isEmpty) ...[
        const SizedBox(height: 10),
        TypingDots(color: style.solid),
      ],
      // 回合里点名其他成员交流 / 质疑 / 求助：单独成块，写明对象和对方的进度。
      for (final call in widget.room.callPostsOf(m.id))
        MemberCallBlock(room: widget.room, post: call.value, compact: widget.compact),
      // 人工席位：等你复制整理好的输入、粘贴外部助手的回复。
      if (streaming) ManualSeatSlot(key: ValueKey('manual-seat:${m.id}'), room: widget.room, message: m),
      if (widget.room.turnReportOf(m) case final report?) ...[
        const SizedBox(height: 8),
        TurnReport(text: report),
      ],
      if (app.showOrchestrator && m.meta['runId'] is String &&
          (m.meta['orchestratorCard'] == true || m.authorId == orchestratorId)) ...[
        const SizedBox(height: 10),
        ListenableBuilder(
          listenable: widget.room,
          builder: (context, _) {
            final rid = m.meta['runId'] as String;
            final run = widget.room.runDetails[rid];
            if (run == null) {
              final requested = _cardRunRequests[widget.room] ??= <String>{};
              if (requested.add(rid)) {
                WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(widget.room.refreshRun(rid)));
              }
              return const SizedBox.shrink();
            }
            return OrchestratorPlanCard(
              room: widget.room,
              run: run,
              compact: widget.compact,
              onOpenConsole: () => app.openOrchestratorConsole(runId: run.id),
              onTapOrchestrator: () => showAgentPage(context, orchestratorId),
            );
          },
        ),
      ],
      if (effectiveAttachments.isNotEmpty) ...[const SizedBox(height: 8), _AttachmentChips(roomId: m.roomId, ids: effectiveAttachments)],
      if (effectiveArtifacts.isNotEmpty) ...[const SizedBox(height: 10), _ArtifactChips(room: widget.room, ids: effectiveArtifacts)],
      if (m.state == MessageState.cancelled || m.state == MessageState.failed || m.state == MessageState.uncertain) ...[
        const SizedBox(height: 8),
        _StateNote(state: m.state, body: m.body),
      ],
    ];

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Pressable(
        key: ValueKey('timeline-turn-${m.id}'),
        onTap: _openProcess,
        onLongPress: () => _showActions(context),
        pressScale: 1,
        tooltip: '打开 ${app.nameOf(m.authorId)} 的完整工作过程',
        child: AnimatedContainer(
          duration: Motion.fast,
          margin: const EdgeInsets.symmetric(vertical: 2),
          padding: EdgeInsets.fromLTRB(widget.compact ? 4 : 10, 10, widget.compact ? 4 : 10, 12),
          decoration: BoxDecoration(
            color: _hover && !widget.compact ? c.hover.withValues(alpha: c.hover.a * 0.7) : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Stack(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  GestureDetector(
                    onTap: m.authorId == systemId || m.authorId == userId
                        ? null
                        : () => showAgentPage(context, m.authorId),
                    child: MemberAvatar(
                      memberId: m.authorId,
                      size: avatarSize,
                      status: streaming ? MemberStatus.streaming : MemberStatus.idle,
                      ring: streaming,
                    ),
                  ),
                  SizedBox(width: widget.compact ? 10 : 12),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: body)),
                  if (!widget.compact) const SizedBox(width: 20),
                ],
              ),
              if (!widget.compact)
                Positioned(
                  top: -4,
                  right: 0,
                  child: _HoverActions(visible: _hover, message: m, room: widget.room),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _showActions(BuildContext context) {
    HapticFeedback.selectionClick();
    final m = widget.message;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: GlassPanel(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  leading: const Icon(Icons.reply_rounded),
                  title: const Text('回复并引用'),
                  onTap: () {
                    widget.room.replyTo.value = m;
                    Navigator.pop(ctx);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.content_copy_rounded),
                  title: const Text('复制正文'),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: widget.room.effectiveBodyOf(m)));
                    Navigator.pop(ctx);
                  },
                ),
                if (m.canDelete && widget.room.capabilities.deleteMessages)
                  ListTile(
                    leading: Icon(Icons.delete_outline_rounded, color: context.colors.danger),
                    title: const Text('删除答复'),
                    onTap: () {
                      Navigator.pop(ctx);
                      unawaited(removeTimelineMessage(context, widget.room, m));
                    },
                  ),
                if (AppScope.read(context).capabilities.roomsFork || AppScope.read(context).isDemo)
                  ListTile(
                    leading: const Icon(Icons.fork_right_rounded),
                    title: const Text('从此消息分叉新圆桌'),
                    onTap: () {
                      Navigator.pop(ctx);
                      unawaited(_promptForkRoom(context, widget.room, m));
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.message, this.to});
  final Message message;

  /// 合并了同回合伴随消息后的收件人（为空时用消息本身的）。
  final List<String>? to;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = message;
    final style = memberStyle(m.authorId);
    final member = app.member(m.authorId)?.value;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 7,
      runSpacing: 4,
      children: [
        Tooltip(
          message: member == null ? app.nameOf(m.authorId) : '${member.name} · ${member.modelLabel}',
          child: Text(
            app.nameOf(m.authorId),
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: style.ink(c.isDark)),
          ),
        ),
        RecipientArrow(to: to ?? m.to),
        // 成员之间的往来：回应了谁的质疑 / 求助，或收到了谁的回应。
        ?callHeaderTag(context, m),
        // 讨论协议：阶段、置信度、质询了谁、回应了哪些争点。
        if (DebateStamp.of(m.meta) case final s?) ...[
          Tag(debateCaption(s), color: c.accent, icon: debateIcon(s.phase)),
          if (s.challenges.isNotEmpty)
            Tag(
              '质询 ${s.challenges.map((x) => app.nameOf(x.target)).toSet().join('、')}'
              '${s.challenges.length > 1 ? ' ×${s.challenges.length}' : ''}',
              color: s.challenges.any((x) => x.severity == IssueSeverity.blocking) ? c.danger : c.warning,
            ),
          if (s.answers.isNotEmpty)
            Tag(s.answers.map((a) => '${a.outcome.label} ${a.issueId}').join(' · '), color: c.info),
        ],
        if (m.purpose != null && m.purpose != 'normal' && m.purpose!.isNotEmpty)
          Tag(
            switch (m.purpose) {
              'decision_needed' => '待你拍板',
              'blocker' => '阻塞项',
              'handoff_to_user' => '交回给你',
              _ => m.purpose!,
            },
            color: m.purpose == 'blocker' ? c.danger : c.warning,
            filled: true,
          ),
        Text(clockLabel(m.createdAt), style: TextStyle(fontSize: 11, color: c.textTertiary)),
        if (m.isStreaming)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TypingDots(color: style.ink(c.isDark), size: 4),
              const SizedBox(width: 5),
              if (app.member(m.authorId) case final n?)
                ValueListenableBuilder<Member>(
                  valueListenable: n,
                  builder: (context, live, _) => Text(
                    live.status == MemberStatus.idle ? '正在回复' : live.status.label,
                    style: TextStyle(
                      fontSize: 11,
                      color: live.status == MemberStatus.awaitingApproval ? c.warning : style.ink(c.isDark),
                    ),
                  ),
                )
              else
                Text('正在回复', style: TextStyle(fontSize: 11, color: style.ink(c.isDark))),
            ],
          ),
      ],
    );
  }
}

/// “→ Carbon”“→ 全群”“→ 你”。
class RecipientArrow extends StatelessWidget {
  const RecipientArrow({super.key, required this.to});
  final List<String> to;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.arrow_forward_rounded, size: 12, color: c.textTertiary),
        const SizedBox(width: 3),
        if (to.isEmpty)
          Text('全群', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: c.textSecondary))
        else
          for (var i = 0; i < to.length; i++) ...[
            if (i > 0) Text('、', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
            Text(
              app.nameOf(to[i]),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: to[i] == userId ? c.textSecondary : memberStyle(to[i]).ink(c.isDark),
              ),
            ),
          ],
      ],
    );
  }
}

class _HoverActions extends StatelessWidget {
  const _HoverActions({required this.visible, required this.message, required this.room});
  final bool visible;
  final Message message;
  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        duration: Motion.fast,
        opacity: visible ? 1 : 0,
        child: AnimatedSlide(
          duration: Motion.medium,
          curve: Motion.emphasized,
          offset: visible ? Offset.zero : const Offset(0, 0.3),
          child: Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: c.cardHigh,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.paneBorder),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconAction(
                  icon: Icons.reply_rounded,
                  size: 26,
                  iconSize: 15,
                  tooltip: '回复并引用',
                  onTap: () => room.replyTo.value = message,
                ),
                IconAction(
                  icon: Icons.content_copy_rounded,
                  size: 26,
                  iconSize: 14,
                  tooltip: '复制正文',
                  onTap: () => Clipboard.setData(ClipboardData(text: room.effectiveBodyOf(message))),
                ),
                if (AppScope.of(context).capabilities.roomsFork || AppScope.of(context).isDemo)
                  IconAction(
                    icon: Icons.fork_right_rounded,
                    size: 26,
                    iconSize: 15,
                    tooltip: '从此消息分叉新圆桌',
                    onTap: () => unawaited(_promptForkRoom(context, room, message)),
                  ),
                if (message.canDelete && room.capabilities.deleteMessages)
                  MessageActionButton(room: room, message: message),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _promptForkRoom(BuildContext context, RoomController room, Message message) async {
  final app = AppScope.read(context);
  final curName = app.roomById(room.roomId)?.name ?? '讨论';
  final ctrl = TextEditingController(text: '$curName（分支）');
  final name = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('从此处分叉新圆桌'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('将复制截至此消息的公开记录、关联附件与纪要，Codex 原生会话会自动 thread/fork 到对应回合。', style: TextStyle(fontSize: 12.5)),
          const SizedBox(height: 12),
          TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: '新圆桌名称', isDense: true, border: OutlineInputBorder()),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('创建分叉圆桌')),
      ],
    ),
  );
  ctrl.dispose();
  if (name == null || name.isEmpty || !context.mounted) return;
  try {
    final receipt = await app.forkRoom(room.roomId, fromMessageId: message.id, name: name);
    if (!context.mounted) return;
    final partial = receipt.partialMessageIds.isEmpty ? '' : '（${receipt.partialMessageIds.length} 条当时输出中的消息保留摘要）';
    Toasts.of(context).show('已分叉新圆桌「$name」，复制 ${receipt.copiedMessages} 条消息$partial');
  } on Object catch (e) {
    if (context.mounted) {
      Toasts.of(context).show('分叉失败：$e');
    }
  }
}

/// 被引用的原话，点击跳转。引用里的 @成员 按普通文字展示。
class _Quote extends StatelessWidget {
  const _Quote({required this.room, required this.id});
  final RoomController room;
  final String id;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final n = room.byId(id);
    if (n == null) return const SizedBox.shrink();
    final q = n.value;
    final style = memberStyle(q.authorId);
    return Pressable(
      onTap: () => room.jumpTo(id),
      tooltip: '跳到原话',
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.fast,
        padding: const EdgeInsets.fromLTRB(10, 1, 6, 1),
        decoration: BoxDecoration(
          color: hi ? c.hover : Colors.transparent,
          border: Border(left: BorderSide(color: style.ink(c.isDark).withValues(alpha: 0.5), width: 2)),
        ),
        child: Row(
          children: [
            Text(app.nameOf(q.authorId), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: style.ink(c.isDark))),
            const SizedBox(width: 6),
            Expanded(
              child: FitText(q.body.replaceAll('\n', ' ').replaceAll(RegExp(r'[`*#>]'), ''), style: TextStyle(fontSize: 12, color: c.textTertiary)),
            ),
            AnimatedOpacity(
              duration: Motion.fast,
              opacity: hi ? 1 : 0,
              child: Icon(Icons.north_east_rounded, size: 13, color: c.textTertiary),
            ),
          ],
        ),
      ),
    );
  }
}

/// 思考过程，可折叠；思考进行中时带流光。
class _Thoughts extends StatefulWidget {
  const _Thoughts({required this.text, required this.seconds, required this.live, required this.color});
  final String text;
  final int? seconds;
  final bool live;
  final Color color;

  @override
  State<_Thoughts> createState() => _ThoughtsState();
}

class _ThoughtsState extends State<_Thoughts> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final open = _open || widget.live;
    final label = widget.live ? '正在思考…' : '思考了 ${widget.seconds ?? 1} 秒';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Pressable(
          onTap: widget.live ? null : () => setState(() => _open = !_open),
          builder: (context, hi, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.psychology_alt_rounded, size: 15, color: widget.live ? widget.color : c.textTertiary),
              const SizedBox(width: 6),
              widget.live
                  ? _Shimmer(color: widget.color, child: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)))
                  : Text(label, style: TextStyle(fontSize: 12, color: hi ? c.text : c.textTertiary, fontWeight: FontWeight.w500)),
              const SizedBox(width: 2),
              if (!widget.live)
                AnimatedRotation(
                  turns: open ? 0.25 : 0,
                  duration: Motion.medium,
                  curve: Motion.emphasized,
                  child: Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
                ),
            ],
          ),
        ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: open
              ? Container(
                  margin: const EdgeInsets.only(top: 6),
                  padding: const EdgeInsets.only(left: 10),
                  decoration: BoxDecoration(border: Border(left: BorderSide(color: c.divider, width: 2))),
                  child: Text(widget.text, style: TextStyle(fontSize: 12.5, height: 1.55, color: c.textTertiary)),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

class _Shimmer extends StatefulWidget {
  const _Shimmer({required this.child, required this.color});
  final Widget child;
  final Color color;

  @override
  State<_Shimmer> createState() => _ShimmerState();
}

class _ShimmerState extends State<_Shimmer> with DecorTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1500));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (VisualPrefs.reduced(context)) {
      _c.value = 0.5;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (rect) {
          final x = -1.0 + 3.0 * _c.value;
          return LinearGradient(
            begin: Alignment(x - 1, 0),
            end: Alignment(x + 1, 0),
            colors: Theme.of(context).brightness == Brightness.dark
                ? [widget.color.withValues(alpha: 0.55), Colors.white, widget.color.withValues(alpha: 0.55)]
                : [widget.color.withValues(alpha: 0.45), Color.lerp(widget.color, Colors.black, 0.25)!, widget.color.withValues(alpha: 0.45)],
            stops: const [0.3, 0.5, 0.7],
          ).createShader(rect);
        },
        child: child,
      ),
      child: widget.child,
    );
  }
}

class _ToolCalls extends StatefulWidget {
  const _ToolCalls({required this.calls, required this.color});
  final List<ToolCall> calls;
  final Color color;

  @override
  State<_ToolCalls> createState() => _ToolCallsState();
}

class _ToolCallsState extends State<_ToolCalls> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final calls = widget.calls;
    final live = calls.where((t) => t.status == ToolStatus.running || t.status == ToolStatus.pending).toList();
    final failed = calls.where((t) => t.status == ToolStatus.failed).length;
    final rest = calls.where((t) => !live.contains(t)).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (rest.isNotEmpty)
          Pressable(
            onTap: () => setState(() => _open = !_open),
            builder: (context, hi, _) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.handyman_outlined, size: 13, color: hi ? c.text : c.textTertiary),
                const SizedBox(width: 6),
                Text(
                  '${rest.length} 个工具调用',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: hi ? c.text : c.textTertiary),
                ),
                if (failed > 0) ...[
                  const SizedBox(width: 6),
                  Text('· $failed 未通过', style: TextStyle(fontSize: 12, color: c.danger)),
                ],
                const SizedBox(width: 2),
                AnimatedRotation(
                  turns: _open ? 0.25 : 0,
                  duration: Motion.medium,
                  curve: Motion.emphasized,
                  child: Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary),
                ),
              ],
            ),
          ),
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: _open && rest.isNotEmpty
              ? Padding(
                  padding: const EdgeInsets.only(top: 7),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [for (final t in rest) _ToolChip(call: t, color: widget.color)],
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
        if (live.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(top: rest.isEmpty ? 0 : 7),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [for (final t in live) _ToolChip(call: t, color: widget.color)],
            ),
          ),
      ],
    );
  }
}

class _ToolChip extends StatelessWidget {
  const _ToolChip({required this.call, required this.color});
  final ToolCall call;
  final Color color;

  IconData get _icon => switch (call.kind) {
        ToolKind.read => Icons.description_outlined,
        ToolKind.edit => Icons.edit_note_rounded,
        ToolKind.execute => Icons.terminal_rounded,
        ToolKind.search => Icons.search_rounded,
        ToolKind.fetch => Icons.cloud_download_outlined,
        ToolKind.other => Icons.extension_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (Color fg, Widget status) = switch (call.status) {
      ToolStatus.running => (
          color,
          SizedBox(width: 11, height: 11, child: OrbitSpinner(color: color)),
        ),
      ToolStatus.pending => (c.warning, Icon(Icons.front_hand_rounded, size: 12, color: c.warning)),
      ToolStatus.done => (c.textSecondary, Icon(Icons.check_rounded, size: 13, color: c.success)),
      ToolStatus.failed => (c.danger, Icon(Icons.block_rounded, size: 12, color: c.danger)),
    };
    final detail = call.detail;
    return Tooltip(
      message: detail ?? call.title,
      child: AnimatedContainer(
        duration: Motion.medium,
        padding: const EdgeInsets.fromLTRB(8, 4, 9, 4),
        decoration: BoxDecoration(
          color: call.status == ToolStatus.pending
              ? c.warning.withValues(alpha: 0.1)
              : (c.isDark ? Colors.white.withValues(alpha: 0.045) : Colors.black.withValues(alpha: 0.04)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_icon, size: 13, color: fg),
            const SizedBox(width: 6),
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: FitText(call.kind == ToolKind.execute && detail != null ? detail : call.title, style: call.kind == ToolKind.execute
                      ? monoStyle(context, size: 11.5, color: fg)
                      : TextStyle(fontSize: 11.5, color: fg, fontWeight: FontWeight.w500)),
              ),
            ),
            const SizedBox(width: 7),
            AnimatedSwitcher(
              duration: Motion.medium,
              transitionBuilder: (child, a) => ScaleTransition(scale: a, child: child),
              child: KeyedSubtree(key: ValueKey(call.status), child: status),
            ),
          ],
        ),
      ),
    );
  }
}

class _ArtifactChips extends StatelessWidget {
  const _ArtifactChips({required this.room, required this.ids});
  final RoomController room;
  final List<String> ids;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return ListenableBuilder(
      listenable: room,
      builder: (context, _) => Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final id in ids)
            if (room.artifact(id) case final a?)
              Pressable(
                onTap: () => app.openArtifact(a.id),
                builder: (context, hi, _) => AnimatedContainer(
                  duration: Motion.fast,
                  padding: const EdgeInsets.fromLTRB(9, 5, 11, 5),
                  decoration: BoxDecoration(
                    color: hi ? c.hover : (c.isDark ? Colors.white.withValues(alpha: 0.045) : Colors.black.withValues(alpha: 0.04)),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        a.kind == ArtifactKind.tests ? Icons.science_outlined : Icons.difference_outlined,
                        size: 16,
                        color: c.accent,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: FitText(a.title, style: monoStyle(context, size: 12, weight: FontWeight.w500)),
                      ),
                      const SizedBox(width: 8),
                      Text('+${a.additions}', style: monoStyle(context, size: 11.5, color: c.success)),
                      if (a.deletions > 0) ...[
                        const SizedBox(width: 4),
                        Text('−${a.deletions}', style: monoStyle(context, size: 11.5, color: c.danger)),
                      ],
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _AttachmentChips extends StatefulWidget {
  const _AttachmentChips({required this.roomId, required this.ids, this.onBubble = false});
  final String roomId;
  final List<String> ids;
  final bool onBubble;

  @override
  State<_AttachmentChips> createState() => _AttachmentChipsState();
}

class _AttachmentChipsState extends State<_AttachmentChips> {
  static final Map<String, AttachmentMeta> _cache = {};
  static const int _maxCacheEntries = 512;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadMetas());
  }

  @override
  void didUpdateWidget(_AttachmentChips oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId || oldWidget.ids.join(',') != widget.ids.join(',')) {
      _loadMetas();
    }
  }

  String _cacheKey(String connKey, String id) => '$connKey/${widget.roomId}/$id';

  Future<void> _loadMetas() async {
    if (!mounted) return;
    final app = AppScope.read(context);
    final connKey = app.connectionKey;
    var changed = false;
    for (final id in widget.ids) {
      final key = _cacheKey(connKey, id);
      if (_cache.containsKey(key)) continue;
      try {
        final meta = await app.backend.getAttachment(widget.roomId, id);
        if (_cache.length >= _maxCacheEntries) _cache.remove(_cache.keys.first);
        _cache[key] = meta;
        changed = true;
      } on Object {
        // 忽略单个元数据读取失败，仍可用 ID 打开预览/下载
      }
    }
    if (changed && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final connKey = AppScope.read(context).connectionKey;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final id in widget.ids)
          Builder(builder: (context) {
            final meta = _cache[_cacheKey(connKey, id)];
            final name = meta?.name ?? '附件 ${shortId(id, keep: 10)}';
            final visual = fileVisualOf(name);
            final tint = widget.onBubble ? Colors.white : visual.color(c.isDark);
            final target = PreviewTarget.attachment(roomId: widget.roomId, attachmentId: id, title: name);
            return Pressable(
              onTap: () => showFilePreviewSheet(context, target),
              tooltip: '$name · 点击预览或下载',
              pressScale: 0.96,
              builder: (context, hi, _) => AnimatedContainer(
                duration: Motion.fast,
                constraints: const BoxConstraints(maxWidth: 240),
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                decoration: BoxDecoration(
                  color: widget.onBubble
                      ? Colors.white.withValues(alpha: hi ? 0.24 : 0.14)
                      : tint.withValues(alpha: hi ? 0.18 : 0.11),
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(
                    color: widget.onBubble ? Colors.white.withValues(alpha: 0.28) : tint.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(visual.icon, size: 14, color: tint),
                    const SizedBox(width: 6),
                    Flexible(
                      child: FitText(name, style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: widget.onBubble ? Colors.white : c.text,
                        )),
                    ),
                    const SizedBox(width: 5),
                    Icon(Icons.visibility_outlined, size: 12.5, color: tint.withValues(alpha: 0.85)),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }
}

class _StateNote extends StatelessWidget {
  const _StateNote({required this.state, this.body = ''});
  final MessageState state;
  final String body;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final reason = body.trim().isEmpty ? '' : '：${failureReason(body)}';
    final (IconData icon, String text, Color color) = switch (state) {
      MessageState.cancelled => (Icons.stop_circle_outlined, '这一轮已取消', c.textTertiary),
      MessageState.failed => (Icons.error_outline_rounded, '这一轮失败了$reason', c.danger),
      MessageState.uncertain => (Icons.help_outline_rounded, '这一轮没有完成$reason', c.warning),
      _ => (Icons.info_outline_rounded, '', c.textTertiary),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 6),
        Flexible(child: Text(text, style: TextStyle(fontSize: 12, color: color))),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 用户气泡
// ---------------------------------------------------------------------------

class _UserBubble extends StatelessWidget {
  const _UserBubble({
    required this.message,
    required this.room,
    required this.compact,
    this.compactIndent = false,
    this.trailing,
  });
  final Message message;
  final RoomController room;
  final bool compact;
  final bool compactIndent;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = message;
    final mode = SendMode.values.asNameMap()[m.meta['mode']];
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 6, horizontal: compact ? 0 : 4),
      child: Row(
        children: [
          SizedBox(width: compactIndent ? 8 : (compact ? 36 : 96)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (m.meta['type'] == 'userSteer')
                      Tag('插话', color: c.accent, filled: true)
                    else if (mode != null && mode != SendMode.group)
                      Tag(mode.label, color: c.textSecondary, filled: true),
                    if (mode == SendMode.group) Tag('仅发到群里 · 不唤醒成员', color: c.textTertiary),
                    if (mode != SendMode.group) RecipientArrow(to: m.to),
                    Text(clockLabel(m.createdAt), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                    MessageActionButton(room: room, message: m),
                    ?trailing,
                  ],
                ),
                const SizedBox(height: 6),
                Container(
                  constraints: const BoxConstraints(maxWidth: 560),
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 11),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color.lerp(c.bubble, Colors.white, 0.08)!, c.bubble],
                    ),
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(20),
                      topRight: Radius.circular(6),
                      bottomLeft: Radius.circular(20),
                      bottomRight: Radius.circular(20),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (m.replyToId != null) ...[
                        _UserQuote(room: room, id: m.replyToId!),
                        const SizedBox(height: 6),
                      ],
                      if (m.body.isNotEmpty)
                        SelectionArea(
                          child: Text(m.body, style: TextStyle(fontSize: 14, height: 1.6, color: c.bubbleText)),
                        ),
                      if (m.attachmentIds.isNotEmpty) ...[
                        if (m.body.isNotEmpty) const SizedBox(height: 8),
                        _AttachmentChips(roomId: m.roomId, ids: m.attachmentIds, onBubble: true),
                      ],
                    ],
                  ),
                ),
                if (m.deliveries.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  _Deliveries(deliveries: m.deliveries, nameOf: app.nameOf),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _UserQuote extends StatelessWidget {
  const _UserQuote({required this.room, required this.id});
  final RoomController room;
  final String id;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final q = room.byId(id)?.value;
    if (q == null) return const SizedBox.shrink();
    return Pressable(
      onTap: () => room.jumpTo(id),
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: const Border(left: BorderSide(color: Colors.white70, width: 2)),
        ),
        child: FitText('${app.nameOf(q.authorId)}：${q.body.replaceAll('\n', ' ')}', style: const TextStyle(fontSize: 12, color: Colors.white70)),
      ),
    );
  }
}

/// 每个收件人各自的接收状态。
class _Deliveries extends StatelessWidget {
  const _Deliveries({required this.deliveries, required this.nameOf});
  final Map<String, DeliveryState> deliveries;
  final String Function(String id) nameOf;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Wrap(
      spacing: 10,
      children: [
        for (final e in deliveries.entries)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSwitcher(
                duration: Motion.medium,
                transitionBuilder: (child, a) => ScaleTransition(scale: a, child: child),
                child: Icon(
                  switch (e.value) {
                    DeliveryState.cancelled => Icons.cancel_outlined,
                    DeliveryState.uncertain => Icons.help_outline_rounded,
                    DeliveryState.queued => Icons.schedule_rounded,
                    DeliveryState.delivered => Icons.done_rounded,
                    DeliveryState.working => Icons.autorenew_rounded,
                    DeliveryState.done => Icons.done_all_rounded,
                    DeliveryState.failed => Icons.error_outline_rounded,
                  },
                  key: ValueKey(e.value),
                  size: 13,
                  color: switch (e.value) {
                    DeliveryState.done => c.success,
                    DeliveryState.failed => c.danger,
                    DeliveryState.working => memberStyle(e.key).solid,
                    _ => c.textTertiary,
                  },
                ),
              ),
              const SizedBox(width: 4),
              Text('${nameOf(e.key)} ${e.value.label}', style: TextStyle(fontSize: 11, color: c.textTertiary)),
            ],
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 系统事件
// ---------------------------------------------------------------------------

class _EventRow extends StatelessWidget {
  const _EventRow({required this.message});
  final Message message;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final meta = message.meta;
    final isHandoff = meta['type'] == 'handoff';
    final from = meta['from'] as String?;
    final to = meta['to'] as String?;
    // 讨论的阶段切换与结束：用强调色的分隔条，并列出本阶段的发言人。
    final debate = DebatePhaseEvent.of(meta);
    final emphasized = debate != null && (debate.isPhase || debate.isDone);
    // 交接事件的正文是宿主写的成员 ID（旧数据里是“carbon → astra”）；按当前显示名重新组织，和卡片上的名字一致。
    final app = AppScope.of(context);
    final n = meta['n'];
    // 不换行空格：窄屏换行时“交接 3”不会把数字单独留在下一行。
    final step = n is num ? ' · ${meta['mode'] == 'discuss' ? '互评' : '交接'} $n' : '';
    // 只改写宿主自动生成的裸文本（“carbon → astra”“Sol → Neon”“本轮已交回用户”），带说明的交接正文保持原样。
    final raw = message.body.trim();
    final bare = isHandoff &&
        from != null &&
        to != null &&
        (raw == '$from → $to' || raw == '${app.nameOf(from)} → ${app.nameOf(to)}' || raw == '本轮已交回用户');
    final text = bare
        ? (to == userId ? '接力完成：${app.nameOf(from)} 的回复就是本轮结果$step' : '${app.nameOf(from)} → ${app.nameOf(to)}$step')
        : message.body;
    // 窄屏（手机）两侧的渐隐线只留一小段，说明文字用满宽度、少换行。
    final narrow = MediaQuery.sizeOf(context).width < 520;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (narrow) SizedBox(width: 14, child: _fadeLine(c, true)) else Expanded(child: _fadeLine(c, true)),
          const SizedBox(width: 10),
          Flexible(
            flex: narrow ? 1 : 4,
            child: Container(
              padding: const EdgeInsets.fromLTRB(6, 4, 12, 4),
              decoration: BoxDecoration(
                color: emphasized ? c.accent.withValues(alpha: c.isDark ? 0.1 : 0.07) : Colors.transparent,
                borderRadius: BorderRadius.circular(20),
                border: emphasized ? Border.all(color: c.accent.withValues(alpha: 0.24)) : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (debate != null && debate.isPhase && debate.members.isNotEmpty) ...[
                    const SizedBox(width: 2),
                    Icon(debateIcon(debate.phase), size: 14, color: c.accent),
                    const SizedBox(width: 6),
                    for (final id in debate.members.take(4)) ...[
                      MemberAvatar(memberId: id, size: 16, ring: false),
                      const SizedBox(width: 2),
                    ],
                    const SizedBox(width: 6),
                  ] else if (isHandoff && from != null && to != null) ...[
                    MemberAvatar(memberId: from, size: 18, ring: false),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Icon(Icons.arrow_forward_rounded, size: 12, color: c.textTertiary),
                    ),
                    MemberAvatar(memberId: to, size: 18, ring: false),
                    const SizedBox(width: 8),
                  ] else ...[
                    const SizedBox(width: 4),
                    Icon(_icon(meta['type'], debate), size: 14, color: emphasized ? c.accent : c.textTertiary),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: FitText(text, style: TextStyle(
                        fontSize: 11.5,
                        color: emphasized ? c.text : c.textSecondary,
                        fontWeight: FontWeight.w500,
                      ), maxLines: 2),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 10),
          if (narrow) SizedBox(width: 14, child: _fadeLine(c, false)) else Expanded(child: _fadeLine(c, false)),
        ],
      ),
    );
  }

  IconData _icon(Object? type, DebatePhaseEvent? debate) => switch (type) {
        'relay.start' => Icons.route_rounded,
        'discuss.start' => Icons.forum_outlined,
        'debate.phase' => debateIcon(debate?.phase),
        'debate.done' => Icons.gavel_rounded,
        'debate.halted' => Icons.pause_circle_outline_rounded,
        'relay.pause' => Icons.pause_circle_outline_rounded,
        'relay.resume' => Icons.play_circle_outline_rounded,
        'relay.stop' => Icons.stop_circle_outlined,
        'relay.limit' => Icons.flag_outlined,
        'turn.cancel' => Icons.cancel_outlined,
        _ => Icons.info_outline_rounded,
      };

  Widget _fadeLine(AppColors c, bool left) => Container(
        height: 1,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: left ? [Colors.transparent, c.divider] : [c.divider, Colors.transparent],
          ),
        ),
      );
}
