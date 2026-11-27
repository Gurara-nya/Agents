import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/format.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/markdown_text.dart';
import '../widgets/member_avatar.dart';

/// 时间线上的一条：用户气泡、成员卡片或系统事件。
class MessageTile extends StatelessWidget {
  const MessageTile({super.key, required this.notifier, required this.room, required this.compact});

  final ValueNotifier<Message> notifier;
  final RoomController room;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Message>(
      valueListenable: notifier,
      builder: (context, m, _) {
        final Widget child = switch (m) {
          Message(isEvent: true) => _EventRow(message: m),
          Message(isUser: true) => _UserBubble(message: m, room: room, compact: compact),
          _ => _AgentCard(message: m, room: room, compact: compact),
        };
        return _Highlight(room: room, id: m.id, child: child);
      },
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
  const _AgentCard({required this.message, required this.room, required this.compact});
  final Message message;
  final RoomController room;
  final bool compact;

  @override
  State<_AgentCard> createState() => _AgentCardState();
}

class _AgentCardState extends State<_AgentCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = widget.message;
    final style = memberStyle(m.authorId, name: app.nameOf(m.authorId));
    final streaming = m.isStreaming;
    final avatarSize = widget.compact ? 30.0 : 34.0;

    final body = <Widget>[
      Padding(
        padding: EdgeInsets.only(right: widget.compact ? 0 : 58),
        child: _Header(message: m),
      ),
      if (m.replyToId != null) ...[const SizedBox(height: 8), _Quote(room: widget.room, id: m.replyToId!)],
      if (m.thoughts.isNotEmpty) ...[
        const SizedBox(height: 8),
        _Thoughts(text: m.thoughts, seconds: m.thinkingSeconds, live: streaming && m.body.isEmpty, color: style.solid),
      ],
      if (m.toolCalls.isNotEmpty) ...[const SizedBox(height: 8), _ToolCalls(calls: m.toolCalls, color: style.solid)],
      if (m.body.isNotEmpty) ...[
        const SizedBox(height: 8),
        AnimatedSize(
          duration: const Duration(milliseconds: 140),
          alignment: Alignment.topLeft,
          child: SelectionArea(
            child: MarkdownText(m.body, caretColor: streaming ? style.solid : null),
          ),
        ),
      ] else if (streaming && m.thoughts.isEmpty && m.toolCalls.isEmpty) ...[
        const SizedBox(height: 10),
        TypingDots(color: style.solid),
      ],
      if (m.artifactIds.isNotEmpty) ...[const SizedBox(height: 10), _ArtifactChips(room: widget.room, ids: m.artifactIds)],
      if (m.state == MessageState.cancelled || m.state == MessageState.failed || m.state == MessageState.uncertain) ...[
        const SizedBox(height: 8),
        _StateNote(state: m.state),
      ],
    ];

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onLongPress: () => _showActions(context),
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 6, horizontal: widget.compact ? 0 : 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: MemberAvatar(
                  memberId: m.authorId,
                  size: avatarSize,
                  status: streaming ? MemberStatus.streaming : MemberStatus.idle,
                ),
              ),
              SizedBox(width: widget.compact ? 10 : 12),
              Expanded(
                child: Stack(
                  children: [
                    AnimatedContainer(
                      duration: Motion.medium,
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                      decoration: BoxDecoration(
                        color: c.card,
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(6),
                          topRight: Radius.circular(18),
                          bottomLeft: Radius.circular(18),
                          bottomRight: Radius.circular(18),
                        ),
                        border: Border.all(
                          color: streaming ? style.solid.withValues(alpha: 0.45) : c.paneBorder,
                        ),
                        boxShadow: [
                          if (streaming) BoxShadow(color: style.solid.withValues(alpha: 0.16), blurRadius: 24),
                          BoxShadow(
                            color: Colors.black.withValues(alpha: c.isDark ? 0.18 : 0.04),
                            blurRadius: 12,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: body),
                    ),
                    if (!widget.compact)
                      Positioned(
                        top: 5,
                        right: 6,
                        child: _HoverActions(visible: _hover, message: m, room: widget.room),
                      ),
                  ],
                ),
              ),
              if (!widget.compact) const SizedBox(width: 40),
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
                    Clipboard.setData(ClipboardData(text: m.body));
                    Navigator.pop(ctx);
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
  const _Header({required this.message});
  final Message message;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final m = message;
    final style = memberStyle(m.authorId);
    final member = app.member(m.authorId)?.value;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 4,
      children: [
        Text(app.nameOf(m.authorId), style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: style.ink(c.isDark))),
        if (member != null)
          Text(member.model, style: monoStyle(context, size: 10.5, color: c.textTertiary)),
        RecipientArrow(to: m.to),
        Text(clockLabel(m.createdAt), style: TextStyle(fontSize: 11, color: c.textTertiary)),
        if (m.isStreaming)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TypingDots(color: style.ink(c.isDark), size: 4),
              const SizedBox(width: 4),
              Text(member?.status.label ?? '正在回复', style: TextStyle(fontSize: 11, color: style.ink(c.isDark))),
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
          Text('全群', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: c.textSecondary))
        else
          for (var i = 0; i < to.length; i++) ...[
            if (i > 0) Text('、', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
            Text(
              app.nameOf(to[i]),
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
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
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.2), blurRadius: 12)],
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
                  onTap: () => Clipboard.setData(ClipboardData(text: message.body)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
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
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
        decoration: BoxDecoration(
          color: hi ? style.solid.withValues(alpha: 0.12) : style.solid.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(10),
          border: Border(left: BorderSide(color: style.solid, width: 2.5)),
        ),
        child: Row(
          children: [
            Icon(Icons.format_quote_rounded, size: 14, color: style.solid),
            const SizedBox(width: 6),
            Text(app.nameOf(q.authorId), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: style.solid)),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                q.body.replaceAll('\n', ' ').replaceAll(RegExp(r'[`*#>]'), ''),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
            ),
            AnimatedOpacity(
              duration: Motion.fast,
              opacity: hi ? 1 : 0,
              child: Icon(Icons.north_east_rounded, size: 13, color: style.solid),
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
                  ? _Shimmer(color: widget.color, child: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)))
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

class _ShimmerState extends State<_Shimmer> with SingleTickerProviderStateMixin {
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
            colors: [widget.color.withValues(alpha: 0.55), Colors.white, widget.color.withValues(alpha: 0.55)],
            stops: const [0.3, 0.5, 0.7],
          ).createShader(rect);
        },
        child: child,
      ),
      child: widget.child,
    );
  }
}

class _ToolCalls extends StatelessWidget {
  const _ToolCalls({required this.calls, required this.color});
  final List<ToolCall> calls;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [for (final t in calls) _ToolChip(call: t, color: color)],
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
          SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.6, color: color)),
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
          color: call.status == ToolStatus.running
              ? color.withValues(alpha: 0.1)
              : (c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.035)),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: call.status == ToolStatus.pending ? c.warning.withValues(alpha: 0.5) : c.paneBorder,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_icon, size: 13, color: fg),
            const SizedBox(width: 6),
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: Text(
                  call.kind == ToolKind.execute && detail != null ? detail : call.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: call.kind == ToolKind.execute
                      ? monoStyle(context, size: 11.5, color: fg)
                      : TextStyle(fontSize: 11.5, color: fg, fontWeight: FontWeight.w500),
                ),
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
                  padding: const EdgeInsets.fromLTRB(10, 7, 12, 7),
                  decoration: BoxDecoration(
                    color: hi ? c.accentSoft : c.cardHigh,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: hi ? c.accent.withValues(alpha: 0.5) : c.paneBorder),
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
                        child: Text(
                          a.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: monoStyle(context, size: 12, weight: FontWeight.w500),
                        ),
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

class _StateNote extends StatelessWidget {
  const _StateNote({required this.state});
  final MessageState state;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (IconData icon, String text, Color color) = switch (state) {
      MessageState.cancelled => (Icons.stop_circle_outlined, '这一轮已取消', c.textTertiary),
      MessageState.failed => (Icons.error_outline_rounded, '这一轮失败了', c.danger),
      MessageState.uncertain => (Icons.help_outline_rounded, '写操作结果待核对：断线时已发出，未收到结果', c.warning),
      _ => (Icons.info_outline_rounded, '', c.textTertiary),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 6),
        Text(text, style: TextStyle(fontSize: 12, color: color)),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 用户气泡
// ---------------------------------------------------------------------------

class _UserBubble extends StatelessWidget {
  const _UserBubble({required this.message, required this.room, required this.compact});
  final Message message;
  final RoomController room;
  final bool compact;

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
          SizedBox(width: compact ? 36 : 96),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (mode != null && mode != SendMode.group)
                      Tag(mode.label, color: c.accent, filled: true),
                    if (mode == SendMode.group) Tag('仅发到群里 · 不唤醒成员', color: c.textTertiary),
                    if (mode != SendMode.group) RecipientArrow(to: m.to),
                    Text(clockLabel(m.createdAt), style: TextStyle(fontSize: 11, color: c.textTertiary)),
                  ],
                ),
                const SizedBox(height: 6),
                Container(
                  constraints: const BoxConstraints(maxWidth: 560),
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 11),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: c.isDark
                          ? const [Color(0xFF3A3F8F), Color(0xFF2A2F6E)]
                          : const [Color(0xFF6366F1), Color(0xFF5B5FEF)],
                    ),
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(18),
                      topRight: Radius.circular(6),
                      bottomLeft: Radius.circular(18),
                      bottomRight: Radius.circular(18),
                    ),
                    border: Border.all(color: Colors.white.withValues(alpha: c.isDark ? 0.08 : 0.0)),
                    boxShadow: [
                      BoxShadow(color: const Color(0xFF5B5FEF).withValues(alpha: c.isDark ? 0.25 : 0.25), blurRadius: 18, offset: const Offset(0, 6)),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (m.replyToId != null) ...[
                        _UserQuote(room: room, id: m.replyToId!),
                        const SizedBox(height: 6),
                      ],
                      SelectionArea(
                        child: Text(m.body, style: const TextStyle(fontSize: 14, height: 1.6, color: Colors.white)),
                      ),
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
        child: Text(
          '${app.nameOf(q.authorId)}：${q.body.replaceAll('\n', ' ')}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: Colors.white70),
        ),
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
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Expanded(child: _fadeLine(c, true)),
          const SizedBox(width: 10),
          Flexible(
            flex: 4,
            child: Container(
              padding: const EdgeInsets.fromLTRB(6, 4, 12, 4),
              decoration: BoxDecoration(
                color: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.04),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: c.paneBorder),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isHandoff && from != null && to != null) ...[
                    MemberAvatar(memberId: from, size: 18, ring: false),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Icon(Icons.arrow_forward_rounded, size: 12, color: c.textTertiary),
                    ),
                    MemberAvatar(memberId: to, size: 18, ring: false),
                    const SizedBox(width: 8),
                  ] else ...[
                    const SizedBox(width: 4),
                    Icon(_icon(meta['type']), size: 14, color: c.textTertiary),
                    const SizedBox(width: 6),
                  ],
                  Flexible(
                    child: Text(
                      message.body,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: c.textSecondary, fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(child: _fadeLine(c, false)),
        ],
      ),
    );
  }

  IconData _icon(Object? type) => switch (type) {
        'relay.start' => Icons.route_rounded,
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
