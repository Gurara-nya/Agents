import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../../state/app_controller.dart';
import '../../state/room_controller.dart';
import '../widgets/common.dart';
import '../widgets/member_avatar.dart';
import '../widgets/segmented_pill.dart';

final _mentionPattern = RegExp(r'@([\w一-龥]*)$');

/// 输入区：选择发言方式（全群 / 点名 / 各自作答 / 接力）、收件人、引用、@ 提及与接力参数。
class Composer extends StatefulWidget {
  const Composer({super.key, required this.room, required this.compact});
  final RoomController room;
  final bool compact;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _doneWhen = TextEditingController();
  SendMode _mode = SendMode.direct;
  final List<String> _to = [];
  int _limit = 8;
  String? _mention;
  bool _sending = false;

  bool get _mobile => Platform.isAndroid || Platform.isIOS;

  @override
  void initState() {
    super.initState();
    _text.addListener(_onText);
    widget.room.replyTo.addListener(_onReply);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_to.isEmpty) {
      final members = _members;
      if (members.isNotEmpty) _to.add(members.first);
    }
  }

  @override
  void dispose() {
    widget.room.replyTo.removeListener(_onReply);
    _text.dispose();
    _doneWhen.dispose();
    _focus.dispose();
    super.dispose();
  }

  List<String> get _members => AppScope.read(context).roomById(widget.room.roomId)?.memberIds ?? const [];

  void _onReply() {
    final reply = widget.room.replyTo.value;
    if (reply == null) return;
    // 回复某位成员时，默认点名这位成员。
    if (!reply.isUser && !reply.isEvent && _members.contains(reply.authorId)) {
      setState(() {
        if (_mode == SendMode.group || _mode == SendMode.direct) {
          _mode = SendMode.direct;
          _to
            ..clear()
            ..add(reply.authorId);
        }
      });
    }
    _focus.requestFocus();
  }

  void _onText() {
    final value = _text.value;
    final cursor = value.selection.baseOffset < 0 ? value.text.length : value.selection.baseOffset;
    final before = value.text.substring(0, cursor.clamp(0, value.text.length));
    final q = _mentionPattern.firstMatch(before)?.group(1);
    setState(() => _mention = q);
  }

  List<String> _suggestions() {
    final q = _mention;
    if (q == null) return const [];
    final app = AppScope.read(context);
    return _members.where((id) => app.nameOf(id).toLowerCase().startsWith(q.toLowerCase())).toList();
  }

  void _pickMention(String id) {
    final app = AppScope.read(context);
    final value = _text.value;
    final cursor = value.selection.baseOffset < 0 ? value.text.length : value.selection.baseOffset;
    final before = value.text.substring(0, cursor);
    final after = value.text.substring(cursor);
    final m = _mentionPattern.firstMatch(before);
    if (m == null) return;
    final head = '${before.substring(0, m.start)}@${app.nameOf(id)} ';
    _text.value = TextEditingValue(text: head + after, selection: TextSelection.collapsed(offset: head.length));
    setState(() {
      _mention = null;
      switch (_mode) {
        case SendMode.group:
          _mode = SendMode.direct;
          _to
            ..clear()
            ..add(id);
        case SendMode.direct:
          if (!_to.contains(id)) {
            if (_to.isEmpty) {
              _to.add(id);
            } else {
              _mode = SendMode.fanout;
              _to.add(id);
            }
          }
        case SendMode.fanout || SendMode.relay:
          if (!_to.contains(id)) _to.add(id);
      }
    });
    _focus.requestFocus();
  }

  void _toggle(String id) {
    setState(() {
      switch (_mode) {
        case SendMode.group:
        case SendMode.direct:
          _mode = SendMode.direct;
          _to
            ..clear()
            ..add(id);
        case SendMode.fanout || SendMode.relay:
          if (_to.contains(id)) {
            if (_to.length > 1) _to.remove(id);
          } else {
            _to.add(id);
          }
      }
    });
  }

  void _setMode(SendMode m) {
    setState(() {
      _mode = m;
      final members = _members;
      if (m == SendMode.direct && _to.length > 1) _to.removeRange(1, _to.length);
      if (m != SendMode.group && _to.isEmpty && members.isNotEmpty) _to.add(members.first);
      if ((m == SendMode.fanout || m == SendMode.relay) && _to.length < 2) {
        for (final id in members) {
          if (!_to.contains(id)) _to.add(id);
        }
      }
    });
  }

  bool get _canSend => _text.text.trim().isNotEmpty && !_sending && (_mode == SendMode.group || _to.isNotEmpty);

  Future<void> _send() async {
    if (!_canSend) return;
    final body = _text.text.trim();
    setState(() => _sending = true);
    _text.clear();
    try {
      await widget.room.send(
        body: body,
        mode: _mode,
        recipients: _mode == SendMode.group ? const [] : List.of(_to),
        handoffLimit: _mode == SendMode.relay ? _limit : null,
        doneWhen: _mode == SendMode.relay ? _doneWhen.text : null,
      );
      if (_mode == SendMode.relay) _doneWhen.clear();
    } on Object catch (e) {
      _text.text = body;
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('发送失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
    _focus.requestFocus();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    final enter = key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;
    final suggestions = _suggestions();
    if (suggestions.isNotEmpty) {
      if (enter || key == LogicalKeyboardKey.tab) {
        _pickMention(suggestions.first);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        setState(() => _mention = null);
        return KeyEventResult.handled;
      }
    }
    if (enter && !_mobile && !HardwareKeyboard.instance.isShiftPressed) {
      if (_text.value.composing.isValid) return KeyEventResult.ignored;
      _send();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && widget.room.replyTo.value != null) {
      widget.room.replyTo.value = null;
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _modeHint(AppController app) {
    final names = [for (final id in _to) app.nameOf(id)];
    return switch (_mode) {
      SendMode.group => '发到群里，不唤醒任何成员',
      SendMode.direct => names.isEmpty ? '选择一位成员' : '只唤醒 ${names.first}，其他成员不会收到这一轮',
      SendMode.fanout => '${names.join('、')} 各自作答，互不接力',
      SendMode.relay => names.length < 2
          ? '接力至少需要两位成员'
          : '从 ${names.first} 开始，依次交给 ${names.skip(1).join(' → ')}，最多交接 $_limit 次',
    };
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, cons) => _build(context, widget.compact || cons.maxWidth < 620),
      );

  Widget _build(BuildContext context, bool compact) {
    final app = AppScope.of(context);
    final c = context.colors;
    final members = _members;
    final suggestions = _suggestions();

    final modePill = SegmentedPill<SendMode>(
      values: SendMode.values,
      selected: _mode,
      label: (m) => m.label,
      icon: compact
          ? null
          : (m) => switch (m) {
                SendMode.group => Icons.forum_outlined,
                SendMode.direct => Icons.alternate_email_rounded,
                SendMode.fanout => Icons.call_split_rounded,
                SendMode.relay => Icons.route_rounded,
              },
      onChanged: _setMode,
      height: 32,
    );

    final chips = AnimatedOpacity(
      duration: Motion.medium,
      opacity: _mode == SendMode.group ? 0.4 : 1,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final id in members) ...[
              _RecipientChip(
                memberId: id,
                selected: _mode != SendMode.group && _to.contains(id),
                order: _mode == SendMode.relay && _to.contains(id) ? _to.indexOf(id) + 1 : null,
                onTap: () => _toggle(id),
              ),
              const SizedBox(width: 6),
            ],
          ],
        ),
      ),
    );

    return GlassPanel(
      radius: 20,
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (compact) ...[
            modePill,
            const SizedBox(height: 8),
            chips,
          ] else
            Row(
              children: [
                SizedBox(width: 380, child: modePill),
                const SizedBox(width: 12),
                Expanded(child: Align(alignment: Alignment.centerRight, child: chips)),
              ],
            ),
          ValueListenableBuilder<Message?>(
            valueListenable: widget.room.replyTo,
            builder: (context, reply, _) => AnimatedSize(
              duration: Motion.medium,
              curve: Motion.emphasized,
              alignment: Alignment.topCenter,
              child: reply == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: _ReplyBar(message: reply, onClose: () => widget.room.replyTo.value = null),
                    ),
            ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: suggestions.isEmpty
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _MentionBar(ids: suggestions, onPick: _pickMention),
                  ),
          ),
          Focus(
            onKeyEvent: _onKey,
            child: TextField(
              controller: _text,
              focusNode: _focus,
              minLines: 1,
              maxLines: 7,
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              style: TextStyle(fontSize: 14.5, height: 1.5, color: c.text),
              cursorColor: c.accent,
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: _mobile ? '输入消息，@ 提及成员' : '输入消息，@ 提及成员 · Enter 发送，Shift+Enter 换行',
                hintStyle: TextStyle(color: c.textTertiary, fontSize: 14),
                contentPadding: const EdgeInsets.fromLTRB(6, 12, 6, 8),
              ),
            ),
          ),
          AnimatedSize(
            duration: Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: _mode != SendMode.relay
                ? const SizedBox(width: double.infinity)
                : _RelayOptions(
                    limit: _limit,
                    onLimit: (v) => setState(() => _limit = v),
                    doneWhen: _doneWhen,
                    compact: compact,
                  ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              IconAction(
                icon: Icons.attach_file_rounded,
                tooltip: '附加文件（接口占位）',
                onTap: () => ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  const SnackBar(content: Text('附件接口尚未接入：将通过 POST /api/v1/rooms/{id}/attachments 上传')),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: AnimatedSwitcher(
                  duration: Motion.medium,
                  transitionBuilder: (child, a) => FadeTransition(
                    opacity: a,
                    child: SlideTransition(
                      position: Tween(begin: const Offset(0, 0.4), end: Offset.zero).animate(a),
                      child: child,
                    ),
                  ),
                  child: Text(
                    _modeHint(app),
                    key: ValueKey('${_mode.name}${_to.join()}$_limit'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _SendButton(
                enabled: _canSend && !(_mode == SendMode.relay && _to.length < 2),
                sending: _sending,
                relay: _mode == SendMode.relay,
                compact: compact,
                onTap: _send,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RecipientChip extends StatelessWidget {
  const _RecipientChip({required this.memberId, required this.selected, required this.onTap, this.order});
  final String memberId;
  final bool selected;
  final int? order;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final style = memberStyle(memberId);
    return Pressable(
      onTap: onTap,
      pressScale: 0.93,
      builder: (context, hi, _) => AnimatedContainer(
        duration: Motion.medium,
        curve: Motion.emphasized,
        padding: const EdgeInsets.fromLTRB(4, 4, 10, 4),
        decoration: BoxDecoration(
          color: selected ? style.solid.withValues(alpha: 0.16) : (hi ? c.hover : Colors.transparent),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: selected ? style.solid.withValues(alpha: 0.7) : c.paneBorder),
          boxShadow: selected ? [BoxShadow(color: style.solid.withValues(alpha: 0.2), blurRadius: 10)] : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<Member>(
              valueListenable: app.member(memberId) ?? ValueNotifier(Member(id: memberId, name: memberId, vendor: Vendor.openai, model: '')),
              builder: (context, m, _) => MemberAvatar(memberId: memberId, size: 22, ring: m.status.isActive, status: m.status),
            ),
            const SizedBox(width: 6),
            Text(
              app.nameOf(memberId),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: selected ? c.text : c.textSecondary,
              ),
            ),
            AnimatedSize(
              duration: Motion.medium,
              curve: Motion.spring,
              child: order == null
                  ? const SizedBox.shrink()
                  : Container(
                      margin: const EdgeInsets.only(left: 6),
                      width: 16,
                      height: 16,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: style.solid, shape: BoxShape.circle),
                      child: Text(
                        '$order',
                        style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Colors.white, height: 1),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReplyBar extends StatelessWidget {
  const _ReplyBar({required this.message, required this.onClose});
  final Message message;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    final style = memberStyle(message.authorId);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: style.solid.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border(left: BorderSide(color: style.solid, width: 2.5)),
      ),
      child: Row(
        children: [
          Icon(Icons.reply_rounded, size: 15, color: style.solid),
          const SizedBox(width: 6),
          Text('回复 ${app.nameOf(message.authorId)}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: style.solid)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message.body.replaceAll('\n', ' '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
          IconAction(icon: Icons.close_rounded, size: 24, iconSize: 14, tooltip: '取消引用（Esc）', onTap: onClose),
        ],
      ),
    );
  }
}

class _MentionBar extends StatelessWidget {
  const _MentionBar({required this.ids, required this.onPick});
  final List<String> ids;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final c = context.colors;
    return Row(
      children: [
        Text('提及', style: TextStyle(fontSize: 11.5, color: c.textTertiary)),
        const SizedBox(width: 8),
        for (var i = 0; i < ids.length; i++) ...[
          FadeSlideIn(
            delay: Duration(milliseconds: 40 * i),
            offset: const Offset(0, 6),
            child: Pressable(
              onTap: () => onPick(ids[i]),
              builder: (context, hi, _) => AnimatedContainer(
                duration: Motion.fast,
                padding: const EdgeInsets.fromLTRB(4, 3, 10, 3),
                decoration: BoxDecoration(
                  color: i == 0 || hi ? memberStyle(ids[i]).solid.withValues(alpha: 0.16) : c.hover,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MemberAvatar(memberId: ids[i], size: 20, ring: false),
                    const SizedBox(width: 6),
                    Text('@${app.nameOf(ids[i])}', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c.text)),
                    if (i == 0) ...[
                      const SizedBox(width: 6),
                      Text('Tab', style: monoStyle(context, size: 10, color: c.textTertiary)),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
        ],
      ],
    );
  }
}

class _RelayOptions extends StatelessWidget {
  const _RelayOptions({required this.limit, required this.onLimit, required this.doneWhen, required this.compact});
  final int limit;
  final ValueChanged<int> onLimit;
  final TextEditingController doneWhen;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final stepper = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.swap_horiz_rounded, size: 16, color: c.textTertiary),
        const SizedBox(width: 6),
        Text('交接上限', style: TextStyle(fontSize: 12, color: c.textSecondary)),
        const SizedBox(width: 6),
        IconAction(icon: Icons.remove_rounded, size: 24, iconSize: 14, onTap: limit > 1 ? () => onLimit(limit - 1) : null),
        SizedBox(
          width: 26,
          child: Center(child: AnimatedNumber(limit, style: monoStyle(context, size: 13, weight: FontWeight.w700))),
        ),
        IconAction(icon: Icons.add_rounded, size: 24, iconSize: 14, onTap: limit < 30 ? () => onLimit(limit + 1) : null),
      ],
    );
    final field = Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: c.isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.paneBorder),
      ),
      child: Row(
        children: [
          Icon(Icons.flag_outlined, size: 15, color: c.textTertiary),
          const SizedBox(width: 6),
          Expanded(
            child: TextField(
              controller: doneWhen,
              style: TextStyle(fontSize: 12.5, color: c.text),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: '完成条件，例如：Sol 提交测试并由我审阅',
                hintStyle: TextStyle(fontSize: 12.5, color: c.textTertiary),
              ),
            ),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 2, 2, 4),
      child: compact
          ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [stepper, const SizedBox(height: 6), field])
          : Row(children: [stepper, const SizedBox(width: 16), Expanded(child: field)]),
    );
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({
    required this.enabled,
    required this.sending,
    required this.relay,
    required this.compact,
    required this.onTap,
  });

  final bool enabled;
  final bool sending;
  final bool relay;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Pressable(
      onTap: enabled ? onTap : null,
      pressScale: 0.9,
      tooltip: relay ? '开始接力' : '发送',
      builder: (context, hi, pressed) => AnimatedContainer(
        duration: Motion.medium,
        curve: Motion.emphasized,
        height: 36,
        padding: EdgeInsets.symmetric(horizontal: compact ? 11 : 14),
        decoration: BoxDecoration(
          gradient: enabled
              ? LinearGradient(
                  colors: relay
                      ? const [Color(0xFF3BE6C4), Color(0xFF2D9CFF)]
                      : const [Color(0xFF8D93FF), Color(0xFF6366F1)],
                )
              : null,
          color: enabled ? null : (c.isDark ? Colors.white.withValues(alpha: 0.06) : Colors.black.withValues(alpha: 0.06)),
          borderRadius: BorderRadius.circular(12),
          boxShadow: enabled
              ? [
                  BoxShadow(
                    color: (relay ? const Color(0xFF2D9CFF) : const Color(0xFF6366F1)).withValues(alpha: hi ? 0.55 : 0.35),
                    blurRadius: hi ? 18 : 12,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSwitcher(
              duration: Motion.medium,
              transitionBuilder: (child, a) => RotationTransition(
                turns: Tween(begin: -0.25, end: 0.0).animate(a),
                child: ScaleTransition(scale: a, child: child),
              ),
              child: sending
                  ? const SizedBox(
                      key: ValueKey('sending'),
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : Icon(
                      relay ? Icons.route_rounded : Icons.arrow_upward_rounded,
                      key: ValueKey(relay),
                      size: 18,
                      color: enabled ? Colors.white : c.textTertiary,
                    ),
            ),
            if (!compact) ...[
              const SizedBox(width: 6),
              Text(
                relay ? '开始接力' : '发送',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: enabled ? Colors.white : c.textTertiary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
